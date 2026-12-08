use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=src/macos_capture.c");
    println!("cargo:rerun-if-changed=src/macos_setup.m");
    println!("cargo:rerun-if-changed=src/macos_av.m");
    println!("cargo:rerun-if-changed=src/macos_virtual.m");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let arch = if env::var("CARGO_CFG_TARGET_ARCH").unwrap() == "aarch64" {
        "arm64"
    } else {
        "x86_64"
    };
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let object = out.join("macos_capture.o");
    assert!(Command::new("xcrun")
        .args(["clang", "-arch", arch, "-mmacosx-version-min=14.0", "-c", "src/macos_capture.c", "-o"])
        .arg(&object).status().unwrap().success());
    let setup = out.join("macos_setup.o");
    assert!(Command::new("xcrun")
        .args(["clang", "-arch", arch, "-mmacosx-version-min=14.0", "-fobjc-arc", "-c", "src/macos_setup.m", "-o"])
        .arg(&setup).status().unwrap().success());
    let av = out.join("macos_av.o");
    assert!(Command::new("xcrun")
        .args(["clang", "-arch", arch, "-mmacosx-version-min=14.0", "-fobjc-arc", "-c", "src/macos_av.m", "-o"])
        .arg(&av).status().unwrap().success());
    let virtual_display = out.join("macos_virtual.o");
    assert!(Command::new("xcrun")
        .args(["clang", "-arch", arch, "-mmacosx-version-min=14.0", "-fobjc-arc", "-c", "src/macos_virtual.m", "-o"])
        .arg(&virtual_display).status().unwrap().success());
    assert!(Command::new("xcrun").args(["ar", "rcs"])
        .arg(out.join("libwayshare_capture.a")).arg(object).arg(setup).arg(av).arg(virtual_display).status().unwrap().success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=wayshare_capture");
    for framework in ["AppKit", "ApplicationServices", "AudioToolbox", "ScreenCaptureKit", "CoreFoundation", "CoreGraphics", "CoreMedia", "CoreVideo", "VideoToolbox"] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}
