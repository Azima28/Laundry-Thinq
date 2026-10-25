# -*- mode: python ; coding: utf-8 -*-


a = Analysis(
    ['main.py'],
    pathex=[],
    binaries=[],
    datas=[],
    hiddenimports=[],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[
        'torch', 'torchvision', 'transformers', 'datasets', 'spacy',
        'scipy', 'matplotlib', 'pandas', 'IPython', 'pytest', 'py',
        'openpyxl', 'PIL', 'Pillow', 'numba', 'llvmlite', 'pyarrow',
        'fsspec', 'botocore', 'boto3', 'sentry_sdk', 'bitsandbytes',
        'thinc', 'tkinter', '_tkinter', 'google', 'grpc'
    ],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name='main',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    upx_exclude=[],
    runtime_tmpdir=None,
    console=False,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
)
