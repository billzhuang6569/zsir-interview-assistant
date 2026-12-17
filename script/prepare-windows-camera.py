"""Stage pinned MIT DirectShow filter sources for MSVC. No system installation."""
import hashlib
import shutil
import sys
import urllib.request
import zipfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
out = Path(sys.argv[1]).resolve()
out.mkdir(exist_ok=True, parents=True)


def fetch(name, url, checksum):
    path = out / name
    if not path.exists():
        urllib.request.urlretrieve(url, path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != checksum:
        raise ValueError("Checksum mismatch for " + name)
    return path


archive = fetch("softcam.zip", "https://codeload.github.com/tshino/softcam/zip/refs/tags/v1.8.1",
                "3435f539b3b1e47d28af56f98fd301f6b2dd225383689c7cb1279dcbf7a8c562")
stage = out / "camera"
shutil.copytree(root / "clients/windows/bridge", stage, dirs_exist_ok=True)
ms = fetch("Microsoft-LICENSE.txt", "https://raw.githubusercontent.com/microsoft/Windows-classic-samples/main/LICENSE",
           "3645a237b872306e4955bc2ce75783537bd7123bcb57332f8819e4cfbcf50b45")
shutil.copyfile(ms, stage / ms.name)
for cmd in stage.glob("*.cmd"):
    cmd.write_bytes(cmd.read_bytes().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n"))
with zipfile.ZipFile(archive) as z:
    for name in z.namelist():
        relative = name.removeprefix("softcam-1.8.1/")
        if name.endswith("/"):
            continue
        if relative == "LICENSE":
            relative = "softcam-LICENSE.txt"
        elif not relative.startswith("src/baseclasses/") and relative not in (
            "src/softcam/softcam.cpp", "src/softcam/softcam.def",
            "src/softcamcore/DShowSoftcam.cpp", "src/softcamcore/DShowSoftcam.h"
        ):
            continue
        file = stage / relative
        file.parent.mkdir(exist_ok=True, parents=True)
        file.write_bytes(z.read(name))


def edit(file, replacements):
    path = stage / "src" / file
    text = path.read_text(encoding="utf-8-sig").replace("DirectShow Softcam", "ZSir Camera")
    for start, end, value in replacements:
        i = text.index(start)
        j = text.index(end, i + len(start)) if end else i + len(start)
        text = text[:i] + value + text[j:]
    path.write_text(text, encoding="utf-8")


edit("softcam/softcam.cpp", [
    ('#include "softcam.h"', None, '#include <windows.h>'),
    ('#include <softcamcore/SenderAPI.h>', None, ''),
    ('// {AEF3', ');', """// {AE0D4D1A-4D9D-4326-B45F-EFAC475230FE}
DEFINE_GUID(CLSID_DShowSoftcam,
0xae0d4d1a, 0x4d9d, 0x4326, 0xb4, 0x5f, 0xef, 0xac, 0x47, 0x52, 0x30, 0xfe"""),
    ("// Softcam Sender API", None, "END_OF_FILTER"),
])
for name, marker in (("softcam.cpp", "END_OF_FILTER"), ("softcam.def", "scCreateCamera")):
    f = stage / "src/softcam" / name
    f.write_text(f.read_text().split(marker)[0].rstrip() + "\n")
edit("softcamcore/DShowSoftcam.h", [
    ('#include "FrameBuffer.h"', None, '#include "CameraFrame.h"'),
    ('HRESULT OnThreadCreate(void) override;', None,
     'HRESULT OnThreadCreate(void) override;\n    HRESULT OnThreadDestroy() override { frames.reset(); return S_OK; }'),
    ('FrameBuffer*    getFrameBuffer();', None, ''),
    ('void            releaseFrameBuffer();', None, ''),
    ('FrameBuffer m_frame_buffer;', None, ''),
    ('uint64_t    m_frame_counter', 'CCritSec m_critsec', 'CameraFrame frames;\n    '),
])
edit("softcamcore/DShowSoftcam.cpp", [
    ('m_frame_buffer(FrameBuffer::open()),', '\n{', 'm_valid(true), m_width(1280), m_height(720), m_framerate(30.f)'),
    ('FrameBuffer* Softcam::getFrameBuffer()', 'SoftcamStream::SoftcamStream(', ''),
    ('HRESULT SoftcamStream::FillBuffer', 'STDMETHODIMP SoftcamStream::Notify',
     'HRESULT SoftcamStream::FillBuffer(IMediaSample* sample) { return frames.fill(sample); }\n\n'),
    ('m_sample_time = 0;', None, 'frames.reset(); m_sample_time = 0;'),
])
