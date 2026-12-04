#![no_main]

libfuzzer_sys::fuzz_target!(|data: &[u8]| osmates_agent::fuzzing::display_layout(data));
