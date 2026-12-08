use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

// The Linux agent carries the PipeWire helper scripts/build/build-pipewire-helper.sh builds (ADR-0246); the musl
// build, which ships, needs it, and a test build on a Linux runner carries none. The Windows agent's version resource
// (ADR-0089) is compiled by the windres of the llvm-mingw that scripts/build/fetch-llvm-mingw.sh puts in the
// repository's .build folder.
fn main() {
    println!("cargo::rerun-if-changed=windows/osmates-agent.rc");
    println!("cargo::rerun-if-changed=../Configs/Shared.xcconfig");
    println!("cargo::rerun-if-env-changed=OSMATES_PIPEWIRE_HELPER");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        let helper = env::var("OSMATES_PIPEWIRE_HELPER")
            .expect("the crate's Cargo configuration names OSMATES_PIPEWIRE_HELPER");
        println!("cargo::rerun-if-changed={helper}");
        let carried = if fs::metadata(&helper).is_ok_and(|file| file.is_file()) {
            helper
        } else {
            assert!(
                env::var("CARGO_CFG_TARGET_ENV").as_deref() != Ok("musl"),
                "{helper} is missing; run scripts/build/build-pipewire-helper.sh .build/pipewire-helper"
            );
            let none = PathBuf::from(variable_or_panic("OUT_DIR")).join("no-pipewire-helper");
            fs::write(&none, []).expect("cannot write into OUT_DIR");
            none.display().to_string()
        };
        println!("cargo::rustc-env=OSMATES_PIPEWIRE_HELPER_FILE={carried}");
        return;
    }
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let variable =
        |name: &str| env::var(name).unwrap_or_else(|_| panic!("Cargo did not set {name}"));
    let arch = variable("CARGO_CFG_TARGET_ARCH");
    assert!(
        arch == "aarch64",
        "the Windows agent builds for aarch64 only, not {arch}"
    );
    let crate_dir = PathBuf::from(variable("CARGO_MANIFEST_DIR"));
    // ProductVersion is the OSMates release the agent ships with, which Xcode reads from here.
    let config = crate_dir.join("../Configs/Shared.xcconfig");
    let product = fs::read_to_string(&config)
        .unwrap_or_else(|error| panic!("cannot read {}: {error}", config.display()))
        .lines()
        .find_map(|line| {
            let value = line
                .strip_prefix("MARKETING_VERSION")?
                .trim_start()
                .strip_prefix('=')?;
            Some(value.trim().to_string())
        })
        .unwrap_or_else(|| panic!("{} sets no MARKETING_VERSION", config.display()));
    let file = variable("CARGO_PKG_VERSION");
    let numbers = |version: &str| {
        let parts: Vec<u16> = version
            .split('.')
            .map(|part| {
                part.parse()
                    .unwrap_or_else(|_| panic!("{version} is not a dotted version"))
            })
            .collect();
        assert!(parts.len() <= 4, "{version} has more than four parts");
        (0..4)
            .map(|index| parts.get(index).copied().unwrap_or(0).to_string())
            .collect::<Vec<_>>()
            .join(",")
    };
    let windres = crate_dir.join("../.build/llvm-mingw/bin/aarch64-w64-mingw32-windres");
    let object = PathBuf::from(variable("OUT_DIR")).join("osmates-agent.res.o");
    let status = Command::new(&windres)
        .arg(format!("-DOSMATES_FILE_NUMBERS={}", numbers(&file)))
        .arg(format!("-DOSMATES_FILE_VERSION={file}"))
        .arg(format!("-DOSMATES_PRODUCT_NUMBERS={}", numbers(&product)))
        .arg(format!("-DOSMATES_PRODUCT_VERSION={product}"))
        .arg("-i")
        .arg(crate_dir.join("windows/osmates-agent.rc"))
        .arg("-o")
        .arg(&object)
        .status()
        .unwrap_or_else(|error| {
            panic!(
                "cannot run {}: {error}; run scripts/build/fetch-llvm-mingw.sh .build/llvm-mingw",
                windres.display()
            )
        });
    assert!(
        status.success(),
        "{} failed with {status}",
        windres.display()
    );
    println!("cargo::rustc-link-arg-bins={}", object.display());
}

fn variable_or_panic(name: &str) -> String {
    env::var(name).unwrap_or_else(|_| panic!("Cargo did not set {name}"))
}
