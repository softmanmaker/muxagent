package codexbin

const ACPVersion = "0.16.0"

// Checksums contains the SHA256 hash of each platform's release archive.
// Computed from: GitHub release asset digests for zed-industries/codex-acp v0.16.0.
var Checksums = map[string]string{
	"aarch64-apple-darwin":       "377f1137945b54d8e689cb600767f6dcfe6e548e01c1f29018862c009c692c8d",
	"x86_64-apple-darwin":        "212fafcf971c75cd4f5060be2d5951bc322f71c49028dbd2531931494c33c784",
	"x86_64-unknown-linux-gnu":   "0a9ad6c31ec9b2b87dccb7e9da3faf5d387e74470d24dbced75a160ed7b22d06",
	"aarch64-unknown-linux-gnu":  "cb72820f53c91a63982a804bd6ab251bde51bc9371d8e638946f02d7d78580b5",
	"x86_64-unknown-linux-musl":  "2e123b97871846fa2e01e835a921f0d7a373a6fc91e76a556dc7cf7eb3910587",
	"aarch64-unknown-linux-musl": "ed84dd4ad213d4cedbb303bea648ccb5552175522395217836eee0bf4f90ca92",
	"x86_64-pc-windows-msvc":     "8f290b2956c9276c1748199641b87005e2236b04a22c23050473a2c7fad59cd7",
	"aarch64-pc-windows-msvc":    "1640fac9ff4893a9aed895ad3e8d529a7b8cdad4f65ff85d3b5c69323857e7b4",
}
