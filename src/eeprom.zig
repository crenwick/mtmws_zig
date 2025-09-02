const microzig = @import("microzig");

const rp2xxx = microzig.hal;
const i2c = rp2xxx.i2c;

pub const EEPROM = struct {
    // ZD24C08A specifications
    const EEPROM_BASE_ADDR: u7 = 0x50;
    const EEPROM_NUM_BYTES: usize = 88;
    const PAGE_SIZE: u16 = 128;
    const MAX_CAL_POINTS: usize = 10;

    // Memory layout constants
    const MAGIC_NUMBER_ADDR: u16 = 0;
    const MAGIC_NUMBER: u16 = 2001;
    const VERSION_ADDR: u16 = 2;
    const CH0_COUNT_ADDR: u16 = 4;
    const CH0_DATA_ADDR: u16 = 5;
    const CH1_COUNT_ADDR: u16 = 45;
    const CH1_DATA_ADDR: u16 = 46;
    const CRC_ADDR: u16 = 86;

    // These are referenced but not defined
    const EEPROM_ADDR_CRC_H: u16 = 86;
    const EEPROM_ADDR_CRC_L: u16 = 87;

    calibration_table: [2][MAX_CAL_POINTS]CalibrationPoint,
    cal_point_counts: [2]u8,
    cal_coeffs: [2]CalCoeffs,
    i2c_instance: i2c.I2C,

    const CalCoeffs = struct {
        m: f32,
        b: f32,
        mi: i32,
        bi: i32,
    };

    const CalibrationPoint = struct {
        voltage: i8, // 4-bit signed voltage (-8 to +7)
        dac_setting: u32, // 24-bit DAC setting
    };

    pub fn init(i2c_instance: i2c.I2C) EEPROM {
        var eeprom = EEPROM{
            .i2c_instance = i2c_instance,
            .calibration_table = undefined,
            .cal_point_counts = [_]u8{3} ** 2, // 3 default points per channel
            .cal_coeffs = [_]CalCoeffs{
                CalCoeffs{ .m = 0.0, .b = 0.0, .mi = 0, .bi = 0 },
                CalCoeffs{ .m = 0.0, .b = 0.0, .mi = 0, .bi = 0 },
            },
        };

        // Set default calibration points for both channels
        for (0..2) |channel| {
            eeprom.calibration_table[channel][0] = CalibrationPoint{ .voltage = -20, .dac_setting = 347700 }; // -2V
            eeprom.calibration_table[channel][1] = CalibrationPoint{ .voltage = 0, .dac_setting = 261200 }; // 0V
            eeprom.calibration_table[channel][2] = CalibrationPoint{ .voltage = 20, .dac_setting = 174400 }; // +2V

            // Initialize remaining slots to safe values
            for (3..MAX_CAL_POINTS) |point| {
                eeprom.calibration_table[channel][point] = CalibrationPoint{ .voltage = 0, .dac_setting = 0 };
            }

            // Calculate initial coefficients based on default calibration
            eeprom.calcCalCoeffs(@intCast(channel));
        }

        return eeprom;
    }

    pub fn readEEPROM(self: *EEPROM) !void {
        // Check magic number
        const magic = try self.readIntFromEEPROM(MAGIC_NUMBER_ADDR);
        if (magic != MAGIC_NUMBER) {
            return error.IntegrityCheckFailed;
        }

        // Read version (for future use)
        const version = try self.readByteFromEEPROM(VERSION_ADDR);
        _ = version; // Currently unused

        // Read all EEPROM data into buffer
        var buf: [EEPROM_NUM_BYTES]u8 = undefined;
        for (0..EEPROM_NUM_BYTES) |i| {
            buf[i] = self.readByteFromEEPROM(@intCast(i)) catch return error.ReadBytesFailed;
        }

        // Verify CRC
        const calculated_crc = crcEncode(buf[0..86]);
        const found_crc = (@as(u16, buf[EEPROM_ADDR_CRC_H]) << 8) | buf[EEPROM_ADDR_CRC_L];

        if (calculated_crc != found_crc) {
            return error.CRCFailed;
        }

        // Parse calibration data
        const buffer_index: usize = 4;
        for (0..2) |channel| {
            // channel 0 = 4, channel 1 = 45
            const channel_offset = buffer_index + (41 * channel);
            var offset = channel_offset;

            self.cal_point_counts[channel] = buf[offset];
            offset += 1;

            for (0..self.cal_point_counts[channel]) |point| {
                // Read voltage (1 byte, signed)
                const target_voltage = @as(i8, @bitCast(buf[offset]));
                offset += 1;

                // Read DAC setting (4 bytes, big-endian)
                var dac_setting: u32 = 0;
                dac_setting |= (@as(u32, buf[offset]) << 24); // MSB
                dac_setting |= (@as(u32, buf[offset + 1]) << 16);
                dac_setting |= (@as(u32, buf[offset + 2]) << 8);
                dac_setting |= @as(u32, buf[offset + 3]); // LSB
                offset += 4;

                // Store in calibration table
                self.calibration_table[channel][point] = CalibrationPoint{
                    .voltage = target_voltage,
                    .dac_setting = dac_setting,
                };
            }

            // Calculate calibration coefficients for this channel
            self.calcCalCoeffs(@intCast(channel));
        }
    }

    fn readByteFromEEPROM(self: *EEPROM, ee_address: u16) !u8 {
        const page_bits = @as(u7, @truncate((ee_address >> 8) & 0x0F));
        const device_addr = i2c.Address.new(EEPROM_BASE_ADDR | page_bits);
        const addr_low_byte = @as(u8, @truncate(ee_address & 0xFF));

        var result_buffer: [1]u8 = undefined;
        try self.i2c_instance.write_then_read_blocking( //
            device_addr, //
            &[_]u8{addr_low_byte}, //   Write the address
            &result_buffer, //          Read the data
            null //                     No timeout (blocks indefinitely)
        );

        return result_buffer[0];
    }

    fn readIntFromEEPROM(self: *EEPROM, ee_address: u16) !u16 {
        const high_byte = try self.readByteFromEEPROM(ee_address);
        const low_byte = try self.readByteFromEEPROM(ee_address + 1);

        return (@as(u16, high_byte) << 8) | low_byte;
    }

    fn crcEncode(data: []const u8) u16 {
        var crc: u16 = 0xFFFF; // Initial CRC value

        for (data) |byte| {
            crc ^= (@as(u16, byte) << 8); // Bring in the next byte

            var bit: u8 = 0;
            while (bit < 8) : (bit += 1) {
                if (crc & 0x8000 != 0) {
                    crc = (crc << 1) ^ 0x1021; // CRC-CCITT polynomial
                } else {
                    crc = crc << 1;
                }
            }
        }

        return crc;
    }

    fn calcCalCoeffs(self: *EEPROM, channel: u8) void {
        var sumV: f32 = 0.0;
        var sumDAC: f32 = 0.0;
        var sumV2: f32 = 0.0;
        var sumVDAC: f32 = 0.0;

        const N_int = self.cal_point_counts[channel];
        const N = @as(f32, @floatFromInt(self.cal_point_counts[channel]));

        for (0..N_int) |i| {
            const point = self.calibration_table[channel][i];

            const v = @as(f32, @floatFromInt(point.voltage)) * 0.1;
            const dac = @as(f32, @floatFromInt(point.dac_setting));

            sumV += v;
            sumDAC += dac;
            sumV2 += v * v;
            sumVDAC += v * dac;
        }

        const denominator = N * sumV2 - sumV * sumV;
        if (denominator != 0) {
            self.cal_coeffs[channel].m = (N * sumVDAC - sumV * sumDAC) / denominator;
        } else {
            self.cal_coeffs[channel].m = 0.0;
        }

        self.cal_coeffs[channel].b = (sumDAC - self.cal_coeffs[channel].m * sumV) / N;
        self.cal_coeffs[channel].mi = @as(i32, @intFromFloat(self.cal_coeffs[channel].m * 1.333333333333333 + 0.5));
        self.cal_coeffs[channel].bi = @as(i32, @intFromFloat(self.cal_coeffs[channel].b + 0.5));
    }
};
