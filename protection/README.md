# Release artifact protection

Original Objective-C sources stay unchanged. Maintenance continues in `AMProjExport/`; the protection wrapper generates temporary copies for the release build. It does not add account checks, network calls, anti-debugging or executable-memory decryption.

Clang AST ranges select literals inside compiled function or method bodies. Global/static initializers, character-array initializers, compile-time expressions, macro expansions, headers, pointer comparisons and format-call arguments are excluded. Each translation unit receives a fresh ChaCha20 key and distinct per-literal nonces. Strings are decoded into ordinary writable data; Objective-C strings are retained in a thread-safe cache. Required Objective-C runtime metadata and public exports keep their original names.

The `Build protected release dylibs` workflow produces a normal baseline and protected copies with identical version inputs. It checks source replacement ranges, public symbols, runtime metadata, dependencies and constructor counts. Generated literal pools are compiled against Foundation and exercised from concurrent workers. These checks do not replace installed-device validation of the home/account pages, import/export, cloud and editor behavior.

Build source snapshots, symbol maps and unprotected review libraries are maintenance material. The repository is public, so the workflow encrypts the review archive to `review-public.pem` before uploading it. The corresponding private key is stored outside this checkout on the maintainer's computer. Keep a private backup of that key and the restored build directory; do not commit them.

To restore a downloaded archive locally:

```text
python protection/review_archive.py decrypt protected-build-review.enc.json LOCAL_PRIVATE_KEY.pem NEW_REVIEW_DIRECTORY
```

Literal encryption and symbol-name obfuscation deter static analysis. They do not enforce a software licence or prevent a compatible host from reusing an extracted library. Distribution/installation-bound authorization is a separate, server-enforced layer and is not enabled by this workflow.
