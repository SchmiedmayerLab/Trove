<!--
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# Grove FHIR package snapshot

The eleven R4 guides were built locally on December 12, 2026 from
`SchmiedmayerLab/grove-fhir` commit `aa185b756bc707fdaf3d202fa69f8061df9c2d6d`
(tree `b8edc1a4573e2bc32cb26d7e4b081c4d557b88c4`). The Git commit signature was verified.
All eleven packages declare version `0.9.0` in `package/package.json`.

The upstream parallel guide build ran the IG Publisher with `-tx n/a -no-network`.
The build logs identify IG Publisher 3.0.3, SUSHI 3.21.1, OpenJDK 21.0.13.0.3
and Ruby 3.3.13. The signed tree contains the build scripts, npm and Bundler
lockfiles, and bootstrap inventory in `Scripts/download-fhir-tools.sh`.

| Verified input | SHA-256 |
| --- | --- |
| IG Publisher 3.0.3 JAR | `eeb61f43ff54d532b8da07c5f5e60bc09c63285f8c5bbb2936467bac049a20af` |
| FHIR Validator 7.0.6 JAR | `2686590539f0b3ba7683149b25d78249f6886c04e2c326e884c5049d8947df89` |
| fhir2.base.template 0.1.0 archive | `b351fa5fcc8edd76f491e129de4aeb35c888265ae0f7b33ea2af0571a7533fed` |
| Companion source archive of Scripts, catalog, LICENSES and CONTRIBUTORS.md | `9c6b7043aad9adaee0769633dfaf204b421b0520b90778a087ddf804b5ad998d` |

Each archive is the corresponding guide’s complete `output/package.tgz`,
renamed for the Trove manifest. To check its compressed bytes from this directory,
run `shasum -a 256 -c SHA256SUMS`. The build outputs and manifest pins were
checked against the same [archive checksums](SHA256SUMS).

The [MIT text](LICENSES/MIT.txt) is copied byte for byte from the signed tree.
The [source license](LICENSE.md) and [contributor list](CONTRIBUTORS.md) retain the upstream license terms and contributor attributions, with Grove FHIR identified in the Markdown header.
The MIT grant covers Grove-authored material.
Each package’s ImplementationGuide resource carries its upstream copyright statement and third-party notices.
