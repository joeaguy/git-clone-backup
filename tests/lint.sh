#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Joseph Annino
# ShellCheck the tool, the tests, and the restore script embedded in the tool.
set -euo pipefail
cd "$(dirname "$0")/.."
shellcheck git-clone-backup tests/lint.sh
shellcheck -S warning tests/run.sh
{
  printf '#!/usr/bin/env bash\nset -euo pipefail\nNAME=a ARCHIVE_SHA256=b DEFAULT_TARGET=c SOURCE_OS=d\n'
  sed -n "/<<'RESTORE_EOF'/,/^RESTORE_EOF/p" git-clone-backup | sed '1d;$d'
} | shellcheck -
