//! Links the audio codec libraries when the `codecs` feature is on (docs/research/audio-format-research.md §9). Nothing
//! happens without the feature. The libraries come from `scripts/build-all.sh codecs`: build/codecs/arm/lib for the
//! radio (armv7 musl), build/codecs/host/lib for everything else (the build machine's tests); WCP_CODECS_DIR overrides.
fn main() {
    println!("cargo:rerun-if-env-changed=WCP_CODECS_DIR");
    if std::env::var_os("CARGO_FEATURE_CODECS").is_none() {
        return;
    }
    let target = std::env::var("TARGET").unwrap_or_default();
    let dir = std::env::var("WCP_CODECS_DIR").unwrap_or_else(|_| {
        let which = if target.starts_with("arm") { "arm" } else { "host" };
        format!("{}/../build/codecs/{which}/lib", std::env::var("CARGO_MANIFEST_DIR").unwrap_or_default())
    });
    for lib in ["wcpcodec", "avcodec", "avutil", "opus"] {
        let f = format!("{dir}/lib{lib}.a");
        if !std::path::Path::new(&f).exists() {
            panic!("feature `codecs`: {f} is missing; run `scripts/build-all.sh codecs` first (or set WCP_CODECS_DIR)");
        }
        println!("cargo:rerun-if-changed={f}");
    }
    println!("cargo:rustc-link-search=native={dir}");
    for lib in ["wcpcodec", "avcodec", "avutil", "opus"] {
        println!("cargo:rustc-link-lib=static={lib}");
    }
    if !target.contains("musl") {
        println!("cargo:rustc-link-lib=m");
    }
}
