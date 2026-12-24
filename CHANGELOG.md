# Changelog

Each release's changes, newest first. The pipeline adds a section for each release, built from the commit messages (see README.md, Commit messages).

## release/1.0.52 (2026-12-24)

### Other

- Pin web version 1.0.52 (chore)

## release/1.0.51 (2026-12-23)

### Other

- Review the new glibc, nss and krb5 findings (chore)
- Pin web version 1.0.51 (chore)

## release/1.0.50 (2026-12-22)

### Changed

- Set each script's globals at the top

### Other

- Pin web version 1.0.50 (chore)

## release/1.0.49 (2026-12-22)

### Other

- Pin web version 1.0.49 (chore)

## release/1.0.48+config.1 (2026-12-22)

### Changed

- Trim comments and docs, and name functions for what they do

## release/1.0.48 (2026-12-22)

### Other

- Pin web version 1.0.48 (chore)

## release/1.0.47+config.1 (2026-12-21)

### Other

- Fix stray text, align docs with the code and set out long lists (docs)

## release/1.0.47 (2026-12-21)

### Other

- Add the MIT license (chore)
- Pin web version 1.0.47 (chore)

## release/1.0.46 (2026-12-21)

### Other

- Fail the pipeline when a commit holds a secret (ci)
- Pin web version 1.0.46 (chore)

## release/1.0.45 (2026-12-21)

### Other

- Link the docs repo by its new name and describe the app as date-only (docs)
- Pin web version 1.0.45 (chore)

## release/1.0.44 (2026-12-21)

### Other

- Review the e2e image's unfixed findings (chore)
- Lint and format the bash scripts (ci)
- Pin web version 1.0.44 (chore)

## release/1.0.43 (2026-12-21)

### Added

- Name each image's chart in the scan decisions

### Other

- Pin web version 1.0.43 (chore)

## release/1.0.42 (2026-12-20)

### Added

- Scan each pinned app image and its test image

### Other

- Pin web version 1.0.42 (chore)

## release/1.0.41+config.1 (2026-12-19)

### Added

- Add a scan review script
- Generate the scan exceptions from one decisions file
- Record each finding's title and description in the scan review

### Fixed

- Restart the registry after garbage collect
- Remove the local e2e image after each run

### Other

- Add the project story to the README (docs)
- Review the scan exceptions (chore)

## release/1.0.41 (2026-12-17)

### Other

- Pin web version 1.0.41 (chore)

## release/1.0.40+config.1 (2026-12-17)

### Other

- Finish the reason comments (docs)

## release/1.0.40 (2026-12-17)

### Other

- State Fluent Bit not affected by CVE-2026-137717 (chore)
- Pin web version 1.0.40 (chore)

## release/1.0.39 (2026-12-16)

### Other

- Pin web version 1.0.39 (chore)

## release/1.0.38+config.1 (2026-12-16)

### Other

- Start reason comments with "Reason: " (docs)

## release/1.0.38 (2026-12-16)

### Fixed

- Name the set live before correctly, and say how to put it back after a failed sync

### Changed

- Read YAML with yq instead of sed and awk

### Other

- Pin web version 1.0.38 (chore)

## release/1.0.37 (2026-12-15)

### Other

- Pin web version 1.0.37 (chore)

## release/1.0.36 (2026-12-14)

### Other

- Pin web version 1.0.36 (chore)

## release/1.0.35 (2026-12-14)

### Other

- Pin web version 1.0.35 (chore)

## release/1.0.34 (2026-12-14)

### Other

- Pin web version 1.0.34 (chore)

## release/1.0.33+config.3 (2026-12-14)

### Changed

- Join the test route to the websecure-test entrance

## release/1.0.33+config.2 (2026-12-14)

### Added

- Serve the live app over https

## release/1.0.33+config.1 (2026-12-14)

### Added

- Serve the test stack over https

## release/1.0.33 (2026-12-12)

### Other

- Pin web version 1.0.33 (chore)

## release/1.0.32 (2026-12-12)

### Other

- Pin web version 1.0.32 (chore)

## release/1.0.31 (2026-12-11)

### Other

- Pin web version 1.0.31 (chore)

## release/1.0.30 (2026-12-11)

### Other

- Pin web version 1.0.30 (chore)

## release/1.0.29 (2026-12-11)

### Other

- Pin web version 1.0.29 (chore)

## release/1.0.28 (2026-12-11)

### Other

- Fail the run when the test version passes its load-time budget (ci)
- Fail the run when the test version's script passes its size budget (ci)
- Pin web version 1.0.28 (chore)

## release/1.0.27 (2026-12-11)

### Other

- Pin web version 1.0.27 (chore)

## release/1.0.26 (2026-12-11)

### Other

- Pin web version 1.0.26 (chore)

## release/1.0.25 (2026-12-11)

### Other

- Pin web version 1.0.25 (chore)

## release/1.0.24 (2026-12-11)

### Other

- Pin web version 1.0.24 (chore)

## release/1.0.23 (2026-12-11)

### Other

- Pin web version 1.0.23 (chore)

## release/1.0.22 (2026-12-11)

### Other

- Pin web version 1.0.22 (chore)

## release/1.0.21 (2026-12-10)

### Other

- Pin web version 1.0.21 (chore)

## release/1.0.20 (2026-12-10)

### Other

- Pin web version 1.0.20 (chore)

## release/1.0.19 (2026-12-10)

### Other

- Pin web version 1.0.19 (chore)

## release/1.0.18 (2026-12-10)

### Other

- Pin web version 1.0.18 (chore)

## release/1.0.17 (2026-12-10)

### Other

- Pin web version 1.0.17 (chore)

## release/1.0.16 (2026-12-10)

### Other

- Pin web version 1.0.16 (chore)

## release/1.0.15 (2026-12-10)

### Added

- Add a check-only pin, refuse a pin in an unfinished folder, and free a test version after any failed run

### Other

- Pin web version 1.0.15 (chore)

## release/1.0.14 (2026-12-10)

### Other

- Pin web version 1.0.14 (chore)

## release/1.0.13 (2026-12-09)

### Added

- Free a failed version's registry names and test branch, and quiet the disk clean-up

### Other

- Pin web version 1.0.13 (chore)

## release/1.0.12 (2026-12-09)

### Other

- Pin web version 1.0.12 (chore)

## release/1.0.11 (2026-12-09)

### Other

- Pin web version 1.0.11 (chore)

## release/1.0.10 (2026-12-09)

### Other

- Pin web version 1.0.10 (chore)

## release/1.0.9 (2026-12-09)

### Other

- Pin web version 1.0.9 (chore)

## release/1.0.8 (2026-12-09)

### Other

- Pin web version 1.0.8 (chore)

## release/1.0.7 (2026-12-08)

### Other

- Pin web version 1.0.7 (chore)

## release/1.0.6 (2026-12-08)

### Other

- Pin web version 1.0.6 (chore)

## release/1.0.5 (2026-12-08)

### Added

- Report failed integration tests to the app pipeline

### Other

- Pin web version 1.0.5 (chore)

## release/1.0.4 (2026-12-08)

### Other

- Pin web version 1.0.4 (chore)

## release/1.0.2 (2026-12-06)

### Other

- Pin web version 1.0.2 (chore)
