"""Single source of release naming, resolved once by the build process.

The version is maintained in release-version.txt (or CFIP_VERSION). The build
DATE is UTC today by default, not a literal in the UI or installer. Repeatable
builds may set SOURCE_DATE_EPOCH, or explicitly CFIP_BUILD_DATE=YYYY-MM-DD.
An installed artifact keeps its build date; merely opening LuCI never relabels
old code as a new release.
"""
from datetime import datetime, date, timezone
import os
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
BASE_VERSION = os.environ.get('CFIP_VERSION', (HERE / 'release-version.txt').read_text().strip()).removeprefix('v')
if not re.fullmatch(r'\d+\.\d+\.\d+', BASE_VERSION):
    raise ValueError('CFIP_VERSION must be a semantic version, e.g. 11.17.1')

if os.environ.get('CFIP_BUILD_DATE'):
    BUILD_DATE = date.fromisoformat(os.environ['CFIP_BUILD_DATE'])
elif os.environ.get('SOURCE_DATE_EPOCH'):
    BUILD_DATE = datetime.fromtimestamp(int(os.environ['SOURCE_DATE_EPOCH']), timezone.utc).date()
else:
    BUILD_DATE = datetime.now(timezone.utc).date()

VERSION = 'v' + BASE_VERSION + '-' + BUILD_DATE.strftime('%Y.%m.%d')
DISPLAY_NAME = 'CF 优选 IP [' + VERSION + ']'
ARCHIVE_NAME = 'CFIP-' + VERSION + '-no-scanner.zip'
ZIP_DATE = (BUILD_DATE.year, BUILD_DATE.month, BUILD_DATE.day, 0, 0, 0)
