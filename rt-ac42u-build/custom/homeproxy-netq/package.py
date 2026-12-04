#!/usr/bin/env python3
"""Package both installers; no scanners, core binaries, credentials or fixtures."""
from pathlib import Path
import hashlib
import sys
import zipfile
HERE=Path(__file__).resolve().parent
sys.path.insert(0,str(HERE.parent/'cfip-no-scanner'))
from release_meta import BASE_VERSION, BUILD_DATE, ZIP_DATE

def main():
    name=f'HomeProxy-netq-CFIP-v{BASE_VERSION}-{BUILD_DATE:%Y.%m.%d}.zip'
    files={
        'homeproxy-ui-layer.sh':(HERE.parent/'homeproxy-ui-layer.sh').read_bytes(),
        'cfip-install.sh':(HERE.parent/'cfip-no-scanner/cfip-install.sh').read_bytes(),
        'README.md':(HERE/'README.md').read_bytes(),
    }
    files['SHA256SUMS']=''.join(hashlib.sha256(data).hexdigest()+'  '+p+'\n' for p,data in files.items()).encode()
    with zipfile.ZipFile(HERE/name,'w',zipfile.ZIP_DEFLATED) as z:
        for p,data in files.items():
            info=zipfile.ZipInfo(p,date_time=ZIP_DATE)
            info.compress_type=zipfile.ZIP_DEFLATED
            info.external_attr=(0o100755 if p.endswith('.sh') else 0o100644)<<16
            z.writestr(info,data)
    archive=HERE/name
    (HERE/(name+'.sha256')).write_text(hashlib.sha256(archive.read_bytes()).hexdigest()+'  '+name+'\n')
    print(f'{name}: {archive.stat().st_size} bytes, {len(files)} files')
if __name__=='__main__':main()
