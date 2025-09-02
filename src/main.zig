const std = @import("std");
const microzig = @import("microzig");
const EEPROM = @import("eeprom.zig").EEPROM;

const rp2xxx = microzig.hal;
const adc = rp2xxx.adc;
const dma = rp2xxx.dma;
const gpio = rp2xxx.gpio;
const i2c = rp2xxx.i2c;
const time = rp2xxx.time;
// const spi = rp2xxx.spi.instance.SPI0;
const ADC = microzig.chip.peripherals.ADC;

const uart = rp2xxx.uart.instance.num(0);
const baud_rate = 115200;
const uart_tx_pin = gpio.num(0);

const i2c0 = i2c.instance.num(0);

// Compile-time pin configuration
const pin_config = rp2xxx.pins.GlobalConfiguration{
    .GPIO0 = .{ .name = "uart_tx", .function = .UART0_TX },
    .GPIO1 = .{ .name = "uart_rx", .function = .UART0_RX },
    .GPIO2 = .{ .name = "pulse_in_1", .direction = .in },
    .GPIO3 = .{ .name = "pulse_in_2", .direction = .in },
    .GPIO4 = .{ .name = "normalization_probe", .direction = .out },
    .GPIO5 = .{ .name = "board_id_2", .direction = .in, .pull = .down },
    .GPIO6 = .{ .name = "board_id_1", .direction = .in, .pull = .down },
    .GPIO7 = .{ .name = "board_id_0", .direction = .in, .pull = .down },
    .GPIO8 = .{ .name = "pulse_out_1", .direction = .out },
    .GPIO9 = .{ .name = "pulse_out_2", .direction = .out },
    .GPIO10 = .{ .name = "led_1", .direction = .out, .function = .PWM5_A },
    .GPIO11 = .{ .name = "led_2", .direction = .out, .function = .PWM5_B },
    .GPIO12 = .{ .name = "led_3", .direction = .out, .function = .PWM6_A },
    .GPIO13 = .{ .name = "led_4", .direction = .out, .function = .PWM6_B },
    .GPIO14 = .{ .name = "led_5", .direction = .out }, // No PWM available
    .GPIO15 = .{ .name = "led_6", .direction = .out }, // No PWM available
    .GPIO16 = .{ .name = "eeprom_sda", .function = .I2C0_SDA },
    .GPIO17 = .{ .name = "eeprom_scl", .function = .I2C0_SCL },
    .GPIO18 = .{ .name = "dac_sck", .function = .SPI0_SCK },
    .GPIO19 = .{ .name = "dac_tx", .function = .SPI0_TX },
    // 20 is not connected
    .GPIO21 = .{ .name = "dac_cs", .function = .SPI0_CSn },
    .GPIO22 = .{ .name = "cv_2", .direction = .out, .function = .PWM3_A },
    .GPIO23 = .{ .name = "cv_1", .direction = .out, .function = .PWM3_B },
    .GPIO24 = .{ .name = "mux_a", .direction = .out },
    .GPIO25 = .{ .name = "mux_b", .direction = .out },
    .GPIO26 = .{ .name = "audio_r_in", .direction = .in, .function = .ADC0 },
    .GPIO27 = .{ .name = "audio_l_in", .direction = .in, .function = .ADC1 },
    .GPIO28 = .{ .name = "mux_io_1", .direction = .in, .function = .ADC2 },
    .GPIO29 = .{ .name = "mux_io_2", .direction = .in, .function = .ADC3 },
};

const pins = pin_config.pins();

const HardwareVersion = enum(u8) {
    Proto1 = 0x2a,
    Proto2_Rev1 = 0x30,
    Rev1_1 = 0x0C,
    Unknown = 0xFF,
};

fn probeHardwareVersion() HardwareVersion {
    // Enable pull-downs and measure
    pins.board_id_0.set_pull(.down);
    pins.board_id_1.set_pull(.down);
    pins.board_id_2.set_pull(.down);
    time.sleep_us(1);

    // Pull-down state in bits 0, 2, 4
    var id_0: u8 = pins.board_id_0.read();
    var id_1: u8 = pins.board_id_1.read();
    var id_2: u8 = pins.board_id_2.read();

    const pd: u8 = id_0 | (id_1 << 2) | (id_2 << 4);

    // Enable pull-ups and measure
    pins.board_id_0.set_pull(.up);
    pins.board_id_1.set_pull(.up);
    pins.board_id_2.set_pull(.up);
    time.sleep_us(1);

    // Pull-up state in bits 1, 3, 5
    id_0 = pins.board_id_0.read();
    id_1 = pins.board_id_1.read();
    id_2 = pins.board_id_2.read();
    const pu: u8 = (id_0 << 1) | (id_1 << 3) | (id_2 << 5);

    // Combine to give 6-bit ID
    const id: u8 = pd | pu;

    // Set pull-downs
    pins.board_id_0.set_pull(.down);
    pins.board_id_1.set_pull(.down);
    pins.board_id_2.set_pull(.down);

    // Proto 2.0: Board identification bits: GPIO Pins 7, 6, 5 = binary bits connected to +3.3 or GND
    //      0 0 0 = Previous boards (pins floating)
    //      1 0 0 = Proto 2.0 this board
    return switch (id) {
        0x2a => .Proto1,
        0x30 => .Proto2_Rev1,
        0x0C => .Rev1_1,
        else => .Unknown,
    };
}

const ComputerCard = struct {
    hardware_version: HardwareVersion,
    eeprom: EEPROM,
    unique_id: u64,

    pub fn setup() ComputerCard {
        // init uart logging
        uart_tx_pin.set_function(.uart);
        uart.apply(.{
            .baud_rate = baud_rate,
            .clock_config = rp2xxx.clock_config,
        });
        rp2xxx.uart.init_logger(uart);

        pin_config.apply();

        // led_1 PWM slice pairs with led 1/2
        pins.led_1.slice().set_wrap(65535); // 16-bit PWM
        pins.led_1.slice().enable();

        // led_3 PWM slice pairs with led 3/4
        pins.led_3.slice().set_wrap(65535);
        pins.led_3.slice().enable();

        pins.led_1.set_level(0);
        pins.led_2.set_level(0);
        pins.led_3.set_level(0);
        pins.led_4.set_level(0);

        pins.cv_1.slice().set_wrap(2047);
        pins.cv_1.slice().enable();

        // i think this slice doesn't need to be setup twice
        // pins.cv_2.slice().set_wrap(2047);
        // pins.cv_2.slice().enable();

        pins.cv_1.set_level(1024);
        pins.cv_2.set_level(1024);

        // initialize the ADC
        adc.apply(.{
            // We want 48kHz audio frames and each frame needs 8 ADC samples:
            //   48kHz × 8 = 384kHz ADC sample rate needed
            .sample_frequency = 384_000,
            .fifo = .{
                .dreq_enabled = true,
                .irq_enabled = false,
                .thresh = 1,
                .shift = false,
            },
            .round_robin = .{
                .ain0 = true,
                .ain1 = true,
                .ain2 = true,
                .ain3 = true,
                .temp_sensor = false,
            },
        });

        adc.select_input(.ain0);

        // USB stuff here

        // Normalisation probe pin
        pins.normalization_probe.put(0);

        i2c0.apply(.{
            .clock_config = rp2xxx.clock_config,
        });

        // Initialize and read EEPROM calibration values
        var e_eeprom = EEPROM.init(i2c0);

        // Attempt to read calibration data from EEPROM
        e_eeprom.readEEPROM() catch |err| switch (err) {
            error.IntegrityCheckFailed => {
                std.log.warn("EEPROM magic number check failed - using default calibration", .{});
            },
            error.CRCFailed => {
                std.log.warn("EEPROM CRC check failed - using default calibration", .{});
            },
            error.ReadBytesFailed => {
                std.log.err("Failed to read from EEPROM - using default calibration", .{});
            },
            else => {
                std.log.err("Unknown EEPROM error: {} - using default calibration", .{err});
            },
        };

        // Read unique card ID
        const id_bytes = rp2xxx.flash.id();
        var unique_id: u64 = undefined;
        unique_id = @bitCast(@as([8]u8, id_bytes[0..8].*));

        // Do some mixing up of the bits using full-cycle 64-bit LCG
        // Should help ensure most bytes change even if many bits of
        // the original flash unique ID are the same between flash chips.
        for (0..20) |_| {
            unique_id = unique_id *% 6364136223846793005 +% 1442695040888963407;
        }

        return ComputerCard{
            .eeprom = e_eeprom,
            .hardware_version = probeHardwareVersion(),
            .unique_id = unique_id,
        };
    }
};

fn setLeds(num_leds: u8) void {
    // pins.led_1.slice().set_wrap(65535); // 16-bit PWM
    // values 0-4095
    pins.led_1.set_level(if (num_leds >= 1) 1000 else 0);
    pins.led_2.set_level(if (num_leds >= 2) 10000 else 0);
    pins.led_3.set_level(if (num_leds >= 3) 32000 else 0);
    pins.led_4.set_level(if (num_leds >= 4) 65535 else 0);
    // pins.led_1.put(if (num_leds >= 1) 1 else 0);
    // pins.led_2.put(if (num_leds >= 2) 1 else 0);
    // pins.led_3.put(if (num_leds >= 3) 1 else 0);
    // pins.led_4.put(if (num_leds >= 4) 1 else 0);
    pins.led_5.put(if (num_leds >= 5) 1 else 0);
    pins.led_6.put(if (num_leds >= 6) 1 else 0);
}

pub fn run() void {
    adc.select_input(pins.audio_r_in);
}

pub fn main() !void {
    const computer_card = ComputerCard.setup();
    _ = computer_card;

    // audio worker stuff
    adc.select_input(.ain0);
    // can we run adc.apply again here?

    // const adc_dma = dma.claim_unused_channel();
    // const spi_dma = dma.claim_unused_channel();

    while (true) : (time.sleep_us(250)) {
        // set the mux and get the output of the main knob
        pins.mux_a.put(0);
        pins.mux_b.put(0);
        const raw_value = adc.convert_one_shot_blocking(pins.mux_io_1) catch {
            std.log.err("ADC conversion failed!", .{});
            continue;
        };

        // Map 0-4095 directly to 0-6 (7 segments)
        // const segments = 7;
        // const mapped_value = @as(u8, @min(segments - 1, raw_value * segments / 4095));

        // Convert to percentage (0-100%)
        const percentage = (@as(f32, @floatFromInt(raw_value)) * 100.0) / 4095.0;

        // Map percentage to integer 0-6
        // 0-14.3% = 0, 14.3-28.6% = 1, 28.6-42.9% = 2, 42.9-57.1% = 3, 57.1-71.4% = 4, 71.4-85.7% = 5, 85.7-100% = 6
        const mapped_value = @as(u8, @intFromFloat(@min(6.0, @floor(percentage / 14.2857))));

        setLeds(mapped_value);
        // std.log.info("temp value: {}", .{raw_value});
    }
}
