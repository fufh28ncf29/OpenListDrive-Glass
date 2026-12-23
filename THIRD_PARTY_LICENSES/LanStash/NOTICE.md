# Upstream Attribution: LanStash (`yuangy1995/dsm-native-client`)

- **Repository**: https://github.com/yuangy1995/dsm-native-client
- **Pinned Commit**: `8f9a15cca87017a14b08fe8809e195097c491e20` (2026-12-21)
- **Copyright**: `Copyright (c) 2026 yuangy1995`
- **Upstream Licensing**:
  1. `LICENSE` — **Apache License 2.0** (preserved verbatim in `THIRD_PARTY_LICENSES/LanStash/LICENSE`).
  2. `LICENSE-MITNC` — **MIT + NO CLAUDE License (MITNC-1.0)** (`LicenseRef-MITNC-1.0`, preserved verbatim in `THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC`).
     - Notice: `MITNC` stands for **MIT + NO CLAUDE** (excluding Anthropic, PBC / Claude and its affiliates/crawlers/pipelines), **NOT** Non-Commercial. Section 2(c) explicitly permits independent licensees to copy, modify, merge, and use the software for their own non-Anthropic purposes while keeping Section 1 & Section 2 notices intact.
- **Usage Scope**:
  - OpenListDrive-Glass is a private, personal, self-compiled software project for the owner's own devices (non-commercial, non-public distribution).
  - All ported/adapted LanStash files retain `Copyright (c) 2026 yuangy1995`, reference `THIRD_PARTY_LICENSES/LanStash/LICENSE` and `THIRD_PARTY_LICENSES/LanStash/LICENSE-MITNC`, and are indexed in `docs/LANSTASH-REUSE-MATRIX.md`.
- **Conflict Note (for future public release audit only)**:
  - If OpenListDrive-Glass is ever publicly distributed in the future, note that `MITNC-1.0` Section 2 ("No Claude Exclusion") imposes a field/party restriction that would conflict with `GNU AGPL-3.0` Section 7 ("further restrictions") for binaries statically linked against `OpenList` Go core (`mobile/ios`, `mobile/android`). For current private personal use, no public distribution occurs; if public distribution is ever planned, obtain upstream clarification or isolate DSM modules from AGPL-linked mobile binaries.
