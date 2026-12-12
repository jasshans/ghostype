# GhostypeInference

GhostypeInference is the local C++ boundary around llama.cpp used by Ghostype's macOS app. It owns model loading, one inference context, one autocomplete sequence, sampler state, KV-cache mutation, cancellation, and token-level results.

The package keeps prompt construction, request identity, streaming policy, text normalization, editor focus, overlays, and text insertion in the Ghostype app.

## Package contents

- `GhostypeInferenceEngine`: the C++ engine exposed to Swift through C++ interop.
- `llama-cpp`: checksum-pinned binary runtime.
- Contract tests and optional model-backed integration tests.

This package retains the original MIT license notice for the adapted inference bridge. See `LICENSE` and Ghostype's third-party notices.
