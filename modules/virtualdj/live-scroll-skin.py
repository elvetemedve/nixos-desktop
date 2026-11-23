"""Build the "Live Scroll" video skin from VirtualDJ's own "for Live".

Usage: vdj-live-scroll-skin VIRTUALDJ_EXE OUTPUT_ZIP

"for Live: live", the built-in video skin the Visuals window shows, cuts
off a long artist and title on the right: the two text zones above the
crossfader, one per deck, have no scroll="yes", unlike the skin's own
"Next Song" lines. Skins cannot set how fast text scrolls, so turning it
on is all there is to change; VirtualDJ has no setting for it either.

The built-in video skins are zip archives inside virtualdj.exe, and no
copy of them is on disk. This finds the one whose live.xml is "for Live",
adds scroll="yes" to those two text zones, renames the skin "Live Scroll"
so it is told apart from the original in the Video Skin list, and writes
the whole archive, artwork included, to OUTPUT_ZIP. VirtualDJ lists every
zip in its data directory's VideoSkins folder.

It is built from the installed program rather than kept in the
repository because the artwork is Atomix's. A skin that no longer looks
the way this expects is an error, not a half-patched copy.
"""

import io
import mmap
import os
import struct
import sys
import tempfile
import zipfile

SKIN_XML = "live.xml"
ORIGINAL_NAME = '<skin name="for Live"'
NEW_NAME = '<skin name="Live Scroll"'
TITLE_ZONE = (
    '<textzone group="horizontal"{} align="center" deck="{}" '
    'attachX="both">'
)

LOCAL_HEADER = b"PK\x03\x04"
END_OF_DIRECTORY = b"PK\x05\x06"


class SkinError(Exception):
    pass


def embedded_archives(exe):
    """Yield every embedded zip that has a SKIN_XML entry, as bytes."""
    name = SKIN_XML.encode()
    pos = exe.find(name)
    while pos >= 0:
        header = pos - 30
        if header >= 0 and exe[header:header + 4] == LOCAL_HEADER:
            name_len = struct.unpack_from("<H", exe, header + 26)[0]
            if name_len == len(name):
                archive = archive_around(exe, header)
                if archive is not None:
                    yield archive
        pos = exe.find(name, pos + 1)


def archive_around(exe, header):
    """The zip that the local header at `header` belongs to, if whole."""
    end = exe.find(END_OF_DIRECTORY, header)
    if end < 0 or end + 22 > len(exe):
        return None
    dir_size, dir_offset, comment_len = struct.unpack_from(
        "<IIH", exe, end + 12)
    start = end - dir_size - dir_offset
    if not 0 <= start <= header:
        return None
    return exe[start:end + 22 + comment_len]


def for_live(exe):
    """The "for Live" archive and its skin XML, as text."""
    found = []
    for data in embedded_archives(exe):
        try:
            archive = zipfile.ZipFile(io.BytesIO(data))
            xml = archive.read(SKIN_XML).decode("utf-8-sig")
        except (zipfile.BadZipFile, KeyError, UnicodeDecodeError):
            continue
        if xml.lstrip().startswith(ORIGINAL_NAME):
            found.append((archive, xml))
    if len(found) != 1:
        raise SkinError(
            f'expected one "for Live" video skin, found {len(found)}')
    return found[0]


def patched(xml):
    """XML with the title zones scrolling and the skin renamed."""
    for deck in ("left", "right"):
        zone = TITLE_ZONE.format("", deck)
        if xml.count(zone) != 1:
            raise SkinError(f"no single title zone for the {deck} deck")
        xml = xml.replace(zone, TITLE_ZONE.format(' scroll="yes"', deck))
    if xml.count(ORIGINAL_NAME) != 1:
        raise SkinError("the skin name is not where it was")
    return xml.replace(ORIGINAL_NAME, NEW_NAME)


def write_archive(archive, xml, path):
    """Copy `archive` to `path` with SKIN_XML replaced, all or nothing."""
    directory = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(dir=directory, suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as out, \
                zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as skin:
            for entry in archive.infolist():
                if entry.filename == SKIN_XML:
                    # The original has a byte-order mark; keep it.
                    content = xml.encode("utf-8-sig")
                else:
                    content = archive.read(entry)
                skin.writestr(entry.filename, content)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__.split("\n\n")[1])
    exe_path, out_path = sys.argv[1:]
    try:
        with open(exe_path, "rb") as f, \
                mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as exe:
            archive, xml = for_live(exe)
            write_archive(archive, patched(xml), out_path)
    except (OSError, SkinError) as e:
        sys.exit(f"vdj-live-scroll-skin: {e}")


if __name__ == "__main__":
    main()
