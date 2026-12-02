#!/usr/bin/env python3
"""Package the Windows companion and its vendored shader, without credentials or caches."""
import argparse
import hashlib
from pathlib import Path
import zipfile


def package(destination):
    root = Path(__file__).resolve().parents[1]
    files = [root / 'Companion' / name for name in (
        'companion.py', 'source_cache.py', 'requirements.txt', 'Start-Companion.cmd', 'Start-Companion.ps1',
        'README.md', 'test_companion.py', 'integration_fixture.py')]
    import ast
    module = ast.parse((root / 'Companion/companion.py').read_text())
    shaders = next(node.value for node in module.body if isinstance(node, ast.Assign)
                   and any(isinstance(t, ast.Name) and t.id == 'AA_HQ_SHADERS' for t in node.targets))
    AA_HQ_SHADERS = ast.literal_eval(shaders)
    files += [root / 'ThirdParty/anime4k-metal/LICENSE']
    files += [root / 'ThirdParty/anime4k-metal/Anime4KMetalCore/Resources/glsl' / name for name in AA_HQ_SHADERS]
    destination.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(destination, 'w', zipfile.ZIP_DEFLATED) as archive:
        for file in files:
            archive.write(file, 'AnimeCloud-HomePC/' + file.relative_to(root).as_posix())
    digest = hashlib.sha256(destination.read_bytes()).hexdigest()
    destination.with_suffix(destination.suffix + '.sha256').write_text(f'{digest}  {destination.name}\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path)
    package(parser.parse_args().destination)
