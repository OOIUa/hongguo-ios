#!/usr/bin/env python3
"""Package the corresponding source and build/test instructions without local build data."""
import hashlib
import json
import os
import re
import sys
import zipfile
from pathlib import Path

root = Path(__file__).resolve().parent.parent
version = json.loads((root / 'Configuration/Release.json').read_text())['version']
if len(sys.argv) > 1:
    if not re.fullmatch(r'v' + re.escape(version) + r'(?:-beta\.[1-9][0-9]*)?', sys.argv[1]):
        sys.exit('Source tag must match Configuration/Release.json')
    version = sys.argv[1][1:]
output = root / f'dist/Hongguo-iOS-{version}-source.zip'
output.parent.mkdir(exist_ok=True)
excluded = {'build', 'dist', 'node_modules', '.git', 'xcuserdata', '__pycache__', '.DS_Store', 'project.xcworkspace'}
count = 0
with zipfile.ZipFile(output, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for directory, children, files in os.walk(root):
        children[:] = sorted(d for d in children if d not in excluded)
        for filename in sorted(files):
            if filename in excluded or filename.endswith('.xcuserstate'): continue
            path = Path(directory) / filename
            if path.is_symlink(): continue
            archive.write(path, 'hongguo-ios/' + path.relative_to(root).as_posix())
            count += 1
digest = hashlib.sha256(output.read_bytes()).hexdigest()
output.with_suffix(output.suffix + '.sha256').write_text(digest + '  ' + output.name + '\n')
print(f'Source archive: {output.name} ({count} files, {output.stat().st_size} bytes)')
