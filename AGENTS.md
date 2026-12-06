# Agent guide

- Pub workspace + melos (`dart run melos <script>`); Flutter pinned by FVM (`.fvmrc`), use `fvm flutter` / `fvm dart`.
- Design and roadmap: `docs/architecture.md`. Follow its phases; Phase 0 (per-stage benchmark + build hooks spike) comes before encoder code.
- Modern Dart syntax (SDK >= 3.13): primary constructors with the constructor doc on an in-body `this;`, dot shorthands, exhaustive switch expressions/patterns, null-aware elements, wildcards. Lints `use_primary_constructors` and `unnecessary_primary_constructor_body` are on.
- `video_encoder_plus` stays pure Dart (no `flutter` import); native code lives in its `native/` folder and is built by `hook/build.dart`.
- Before committing: `dart run melos analyze`, `dart run melos format:check`, `dart run melos test`.
- CI runs only by manual dispatch.
- Commit messages: no `Co-Authored-By` or other AI attribution lines.
