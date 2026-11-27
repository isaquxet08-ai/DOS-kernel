// Minimal UEFI type definitions for x86_64-unknown-uefi
// Based on UEFI Specification 2.10

pub const Status = usize;
pub const Uintn = usize;
pub const Handle = *anyopaque;
pub const Event = *anyopaque;

pub const Char16 = u16;

pub const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

pub const Color = enum(u8) {
    black = 0,
    blue,
    green,
    cyan,
    red,
    magenta,
    brown,
    light_gray,
    dark_gray,
    light_blue,
    light_green,
    light_cyan,
    light_red,
    light_magenta,
    yellow,
    white,
};

pub const InputKey = extern struct {
    scan_code: u16,
    unicode_char: u16,
};

pub const MemoryType = enum(u32) {
    reserved = 0,
    loader_code,
    loader_data,
    boot_services_code,
    boot_services_data,
    runtime_services_code,
    runtime_services_data,
    conventional_memory,
    unusable_memory,
    acpi_reclaim_memory,
    acpi_memory_nvs,
    memory_mapped_io,
    memory_mapped_io_port_space,
    pal_code,
    persistent_memory,
    max_memory_type,
    plus_reserved = 0x7FFFFFFF,
};

pub const MemoryDescriptor = extern struct {
    type: MemoryType,
    physical_start: u64,
    virtual_start: u64,
    number_of_pages: u64,
    attribute: u64,
};

pub const ResetType = enum(u32) {
    cold = 0,
    warm,
    platform_specific,
    max,
};

pub const SimpleTextOutput = extern struct {
    reset: ?*const fn (*SimpleTextOutput, bool) callconv(.C) Status = null,
    output_string: ?*const fn (*SimpleTextOutput, [*]const Char16) callconv(.C) Status = null,
    test_string: ?*const fn (*SimpleTextOutput, [*]const Char16) callconv(.C) Status = null,
    query_mode: ?*const fn (*SimpleTextOutput, Uintn, *Uintn, *Uintn) callconv(.C) Status = null,
    set_mode: ?*const fn (*SimpleTextOutput, Uintn) callconv(.C) Status = null,
    set_attribute: ?*const fn (*SimpleTextOutput, Color, Color) callconv(.C) Status = null,
    clear_screen: ?*const fn (*SimpleTextOutput) callconv(.C) Status = null,
    set_cursor_position: ?*const fn (*SimpleTextOutput, Uintn, Uintn) callconv(.C) Status = null,
    enable_cursor: ?*const fn (*SimpleTextOutput, bool) callconv(.C) Status = null,
    mode: ?*SimpleTextOutputMode = null,
};

pub const SimpleTextOutputMode = extern struct {
    max_column: i32,
    max_row: i32,
    column: i32,
    row: i32,
    attribute: i32,
    cursor_visible: bool,
};

pub const BootServices = extern struct {
    hdr: [6]usize,
    raise_tpl: ?*const anyopaque = null,
    restore_tpl: ?*const anyopaque = null,
    allocate_pages: ?*const anyopaque = null,
    free_pages: ?*const anyopaque = null,
    get_memory_map: ?*const fn (*Uintn, ?*anyopaque, *Uintn, *Uintn, *u32) callconv(.C) Status = null,
    allocate_pool: ?*const anyopaque = null,
    free_pool: ?*const anyopaque = null,
    create_event: ?*const anyopaque = null,
    set_timer: ?*const anyopaque = null,
    wait_for_event: ?*const anyopaque = null,
    signal_event: ?*const anyopaque = null,
    close_event: ?*const anyopaque = null,
    check_event: ?*const anyopaque = null,
    install_protocol_interface: ?*const anyopaque = null,
    reinstall_protocol_interface: ?*const anyopaque = null,
    uninstall_protocol_interface: ?*const anyopaque = null,
    handle_protocol: ?*const anyopaque = null,
    register_protocol_notify: ?*const anyopaque = null,
    locate_handle: ?*const anyopaque = null,
    locate_device_path: ?*const anyopaque = null,
    install_configuration_table: ?*const anyopaque = null,
    load_image: ?*const anyopaque = null,
    start_image: ?*const anyopaque = null,
    exit: ?*const anyopaque = null,
    unload_image: ?*const anyopaque = null,
    exit_boot_services: ?*const fn (Handle, Uintn) callconv(.C) Status = null,
    get_next_monotonic_count: ?*const anyopaque = null,
    stall: ?*const anyopaque = null,
    set_watchdog_timer: ?*const anyopaque = null,
    connect_controller: ?*const anyopaque = null,
    disconnect_controller: ?*const anyopaque = null,
    open_protocol: ?*const anyopaque = null,
    close_protocol: ?*const anyopaque = null,
    open_protocol_information: ?*const anyopaque = null,
    protocols_per_handle: ?*const anyopaque = null,
    locate_handle_buffer: ?*const anyopaque = null,
    locate_protocol: ?*const anyopaque = null,
    install_multiple_protocol_interfaces: ?*const anyopaque = null,
    uninstall_multiple_protocol_interfaces: ?*const anyopaque = null,
    calculate_crc32: ?*const anyopaque = null,
    copy_mem: ?*const anyopaque = null,
    set_mem: ?*const anyopaque = null,
    create_event_ex: ?*const anyopaque = null,
};

pub const RuntimeServices = extern struct {
    hdr: [6]usize,
    get_time: ?*const anyopaque = null,
    set_time: ?*const anyopaque = null,
    get_wakeup_time: ?*const anyopaque = null,
    set_wakeup_time: ?*const anyopaque = null,
    set_virtual_address_map: ?*const anyopaque = null,
    convert_pointer: ?*const anyopaque = null,
    get_variable: ?*const anyopaque = null,
    get_next_variable_name: ?*const anyopaque = null,
    set_variable: ?*const anyopaque = null,
    get_next_high_mono_count: ?*const anyopaque = null,
    reset_system: ?*const fn (ResetType, Status, ?[*:0]const Char16) callconv(.C) Status = null,
    update_capsule: ?*const anyopaque = null,
    query_capsule_capabilities: ?*const anyopaque = null,
    query_variable_info: ?*const anyopaque = null,
};

pub const ConfigurationTable = extern struct {
    vendor_guid: Guid,
    vendor_table: ?*anyopaque,
};

pub const SystemTable = extern struct {
    hdr: [6]usize,
    firmware_vendor: [*]const Char16,
    firmware_revision: u32,
    con_in_handle: Handle,
    con_in: ?*anyopaque,
    con_out_handle: Handle,
    con_out: *SimpleTextOutput,
    stderr_handle: Handle,
    stderr: ?*SimpleTextOutput,
    runtime_services: *RuntimeServices,
    boot_services: *BootServices,
    number_of_table_entries: Uintn,
    configuration_table: [*]ConfigurationTable,
};
