# Third-party notices

This is a modified source distribution, named LiquidIME and using an independent bundle ID and data directory. It does not replace AFM 拼音 or Squirrel. The combined source is prepared for release under [GPL-3.0-only](LICENSE), using the Artistic License 2.0 §4(c)(ii) option for modified afm-ime code. Upstream notices remain in force.

| Component | Origin and changes | Terms |
| --- | --- | --- |
| afm-ime | [Bemly/afm-ime](https://github.com/Bemly/afm-ime). Swift IMK frontend, Foundation Models integration and supporting code are modified: Rime replaces the original dictionary engine; candidate UI, learning, packaging and optional integrations are changed. Legacy UI and bundled dictionaries are omitted. The original imported revision is not recorded. | [Original Artistic-2.0](LICENSES/Artistic-2.0.txt) |
| Squirrel | [rime/squirrel](https://github.com/rime/squirrel/tree/5304e300cf5c57eb25b0541440aaf3c9921168b6). Adapted IMK lifecycle/key routing in `InputController.swift`, macOS key mapping and reserved properties; Squirrel UI is not bundled. | [GPL-3.0-only](LICENSE) |
| librime C API | [rime/librime](https://github.com/rime/librime). Header copies and modified C bridges in `Sources/CRime*`. | [BSD-3-Clause](LICENSES/librime-BSD-3-Clause.txt) |
| X11 key symbols | The Open Group and Digital Equipment Corporation; notices are preserved in the two headers in `Sources/CRimeStd/include/X11/`. | See the headers. |
| Rime engine and plugins | Loaded from a user-installed Squirrel; no dylibs are copied into the source release or default local app bundle. | See Squirrel and each upstream dependency. |
| Rime Ice | [iDvel/rime-ice](https://github.com/iDvel/rime-ice/tree/31ab2d1b4d0b12e94ec7346d9994998c4b02ff25), fetched separately by `scripts/setup_rime.sh`. | Upstream GPL-3.0 plus file-specific data notices; not redistributed here. |
| Optional character metadata | Locally generated from stroke data, radical-pinyin data and Unicode Unihan. The TSV is not shipped. | Preserve the source datasets’ notices before redistributing generated output. |

Apple frameworks and the on-device model are provided by macOS and are not redistributed. LiquidIME is not affiliated with Apple or with the upstream projects.
