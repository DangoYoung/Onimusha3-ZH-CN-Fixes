#Requires -Version 5.1
[CmdletBinding()]
param([string]$GamePath)

$ErrorActionPreference = 'Stop'

if (-not $PSBoundParameters.ContainsKey('GamePath')) {
    $GamePath = $PSScriptRoot
}

function Get-Sha256([byte[]]$Bytes) {
    $stream = [IO.MemoryStream]::new($Bytes)
    try {
        (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash
    } finally {
        $stream.Dispose()
    }
}

function New-CroppedArchive([byte[]]$Archive) {
    if (-not ('Onimusha3EiffelResourceFix' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;

public static class Onimusha3EiffelResourceFix
{
    private const int WindowSize = 4096;
    private const int InitialWriteOffset = 0xFEE;
    private const int CpkHeaderSize = 16;
    private const int CropOffset = 0x38070;
    private const int PaletteOffset = 0x40070;

    public static byte[] Build(byte[] archive)
    {
        // The caller verifies the original archive's hash before rebuilding it.
        // The two Chinese texture banks are the last two entries in this LINK file.
        const int traditionalEntry = 0x108;
        const int simplifiedEntry = 0x118;
        int textureBanksOffset = BitConverter.ToInt32(archive, traditionalEntry + 4);
        byte[] prefix = new byte[textureBanksOffset];
        Array.Copy(archive, prefix, prefix.Length);

        using (var output = new MemoryStream())
        {
            output.Position = prefix.Length;
            foreach (int entry in new[] { traditionalEntry, simplifiedEntry })
            {
                int start = BitConverter.ToInt32(archive, entry + 4);
                int storedSize = BitConverter.ToInt32(archive, entry + 8);
                byte[] cropped = CropLastTexture(DecodeCpk(archive, start, storedSize));
                byte[] compressed = EncodeCpk(cropped);
                WriteInt32(prefix, entry + 4, (int)output.Position);
                WriteInt32(prefix, entry + 8, (compressed.Length + 15) & ~15);
                output.Write(compressed, 0, compressed.Length);
                while ((output.Position & 15) != 0)
                    output.WriteByte(0);
            }
            output.Position = 0;
            output.Write(prefix, 0, prefix.Length);
            return output.ToArray();
        }
    }

    private static byte[] CropLastTexture(byte[] bank)
    {
        // A pixel index of 0 is transparent. Keep the top 128 rows of texture 5
        // and move the palette immediately after the shortened texture.
        for (int i = CropOffset; i < PaletteOffset; i++)
            if (bank[i] != 0)
                throw new InvalidDataException("The lower half of the last texture is not empty.");
        if (BitConverter.ToInt32(bank, PaletteOffset) != 0)
            throw new InvalidDataException("Palette index 0 is not transparent.");

        byte[] cropped = new byte[bank.Length - (PaletteOffset - CropOffset)];
        Array.Copy(bank, cropped, CropOffset);
        Array.Copy(bank, PaletteOffset, cropped, CropOffset, bank.Length - PaletteOffset);
        WriteInt32(cropped, 4, cropped.Length);
        WriteInt32(cropped, 0x54, 0x8000);
        cropped[0x59] = 7; // Height exponent for 128 pixels.
        WriteInt32(cropped, 0x60, CropOffset);
        return cropped;
    }

    private static byte[] DecodeCpk(byte[] archive, int start, int storedSize)
    {
        if (BitConverter.ToUInt32(archive, start) != 0x304B5043)
            throw new InvalidDataException("Expected a CPK0 block.");
        int end = start + BitConverter.ToInt32(archive, start + 4);
        int read = start + CpkHeaderSize;
        if (end > start + storedSize)
            throw new InvalidDataException("CPK0 length exceeds the LINK entry.");

        byte[] bank = new byte[BitConverter.ToInt32(archive, start + 8)];
        byte[] ring = new byte[WindowSize];
        int write = InitialWriteOffset;
        int position = 0;
        while (position < bank.Length)
        {
            int flags = archive[read++];
            for (int bit = 0; bit < 8 && position < bank.Length; bit++)
            {
                if ((flags & (1 << bit)) != 0)
                {
                    byte value = archive[read++];
                    bank[position++] = value;
                    ring[write] = value;
                    write = (write + 1) & (WindowSize - 1);
                }
                else
                {
                    int low = archive[read++];
                    int high = archive[read++];
                    int reference = low | ((high & 0xF0) << 4);
                    int count = (high & 0x0F) + 3;
                    for (int i = 0; i < count; i++)
                    {
                        byte value = ring[(reference + i) & (WindowSize - 1)];
                        bank[position++] = value;
                        ring[write] = value;
                        write = (write + 1) & (WindowSize - 1);
                    }
                }
                if (read > end)
                    throw new InvalidDataException("Truncated CPK0 block.");
            }
        }
        return bank;
    }

    private static byte[] EncodeCpk(byte[] bank)
    {
        // CPK0 uses flag bits from least to most significant. A 1 marks a
        // literal. A 0 stores a ring offset and a match of 3 through 18 bytes.
        const int MaxCandidates = 32;
        var latest = new Dictionary<int, int>();
        var previous = new int[bank.Length];
        var output = new List<byte>(bank.Length);
        output.AddRange(new byte[CpkHeaderSize]);
        int position = 0;
        while (position < bank.Length)
        {
            int control = output.Count;
            output.Add(0);
            for (int bit = 0; bit < 8 && position < bank.Length; bit++)
            {
                int length = 0;
                int matchPosition = 0;
                int limit = Math.Min(18, bank.Length - position);
                int candidate;
                if (limit >= 3 && latest.TryGetValue(Key(bank, position), out candidate))
                {
                    for (int tried = 0; tried < MaxCandidates && candidate >= 0; tried++)
                    {
                        if (position - candidate > WindowSize)
                            break;
                        int match = 3;
                        while (match < limit && bank[candidate + match] == bank[position + match])
                            match++;
                        if (match > length)
                        {
                            length = match;
                            matchPosition = candidate;
                            if (match == limit)
                                break;
                        }
                        candidate = previous[candidate];
                    }
                }
                if (length >= 3)
                {
                    int offset = (InitialWriteOffset + matchPosition) & (WindowSize - 1);
                    output.Add((byte)(offset & 0xFF));
                    output.Add((byte)(((offset >> 4) & 0xF0) | (length - 3)));
                }
                else
                {
                    output[control] |= (byte)(1 << bit);
                    output.Add(bank[position]);
                    length = 1;
                }
                int next = position + length;
                for (; position < next && position + 2 < bank.Length; position++)
                {
                    int key = Key(bank, position);
                    int last;
                    previous[position] = latest.TryGetValue(key, out last) ? last : -1;
                    latest[key] = position;
                }
                position = next;
            }
        }

        byte[] block = output.ToArray();
        WriteInt32(block, 0, 0x304B5043);
        WriteInt32(block, 4, block.Length);
        WriteInt32(block, 8, bank.Length);
        return block;
    }

    private static int Key(byte[] bank, int offset)
    {
        return bank[offset] | (bank[offset + 1] << 8) | (bank[offset + 2] << 16);
    }

    private static void WriteInt32(byte[] buffer, int offset, int value)
    {
        Array.Copy(BitConverter.GetBytes(value), 0, buffer, offset, 4);
    }
}
'@
    }
    return ,([Onimusha3EiffelResourceFix]::Build($Archive))
}

$game = (Resolve-Path -LiteralPath $GamePath).ProviderPath
$exe = Join-Path $game 'oni3.exe'
$exeHash = '4F4DA70B6155B8617F0D777E6C28338A70AB314E1C556E25E41151C37B34B5B2'
if (!(Test-Path -LiteralPath $exe -PathType Leaf) -or
    (Get-FileHash -LiteralPath $exe).Hash -ne $exeHash) {
    throw 'This fix requires the matching Simplified Chinese PC 1.0.0.1 executable.'
}

$itemFolder = (Resolve-Path -LiteralPath (Join-Path $game 'Image/Item')).ProviderPath
$book = Join-Path $itemFolder 'monjo7a.ldt'
$originalBackup = "$book.before-eiffel-resource-fix.bak"
$originalHash = 'CA65651F631562421989FA5F45A91D132F6A9DD2DB18B70F35DDCEEFDC023C2E'
$fixedHash = 'CD61E062D575F520203364488BFA15C423117791BB574EEDBE5BEDF312A1CB7F'
$oldPlugin = Join-Path $game 'scripts/Onimusha3.EiffelDocumentFix.asi'
$disabledPlugin = "$oldPlugin.disabled"

$pathHash = Get-Sha256 ([Text.Encoding]::UTF8.GetBytes($book.ToUpperInvariant()))
$mutex = [Threading.Mutex]::new($false, "Local\Onimusha3EiffelResourceFix_$pathHash")
$hasLock = $false
$staged = $null
try {
    try {
        $hasLock = $mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $hasLock = $true
    }
    if (-not $hasLock) {
        throw 'The Eiffel Tower resource fix is already running for this game folder.'
    }

    $raw = [IO.File]::ReadAllBytes($book)
    $bookHash = Get-Sha256 $raw
    if ($bookHash -ne $originalHash -and $bookHash -ne $fixedHash) {
        throw 'Unrecognized monjo7a.ldt. Restore the matching original Chinese PC resource before retrying.'
    }

    $oldPluginPresent = [IO.File]::Exists($oldPlugin)
    $disabledPluginPresent = [IO.File]::Exists($disabledPlugin)
    if ($oldPluginPresent -and $disabledPluginPresent -and
        (Get-FileHash -LiteralPath $oldPlugin).Hash -ne (Get-FileHash -LiteralPath $disabledPlugin).Hash) {
        throw "A different disabled ASI already exists. Move it aside before retrying: $disabledPlugin"
    }

    if ($bookHash -eq $originalHash) {
        $backupForReplace = $originalBackup
        if ([IO.File]::Exists($originalBackup)) {
            if ((Get-FileHash -LiteralPath $originalBackup).Hash -ne $originalHash) {
                throw "The existing backup does not match the original resource. Move it aside before retrying: $originalBackup"
            }
            $backupForReplace = [NullString]::Value
        }

        $cropped = New-CroppedArchive $raw
        if ((Get-Sha256 $cropped) -ne $fixedHash) {
            throw 'The rebuilt resource failed verification.'
        }

        $staged = Join-Path $itemFolder ('monjo7a.{0}.tmp' -f [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllBytes($staged, $cropped)
    }

    if ($staged -or $oldPluginPresent) {
        if (Get-Process -Name oni3,Oni3Launcher -ErrorAction SilentlyContinue) {
            throw 'Close the game and launcher before installing the fix.'
        }
    }

    if ($staged) {
        if ((Get-FileHash -LiteralPath $book).Hash -ne $originalHash) {
            throw 'monjo7a.ldt changed during installation. Retry after closing other game tools.'
        }
        [IO.File]::Replace($staged, $book, $backupForReplace)
        Write-Host 'The Eiffel Tower resource fix is installed.'
        Write-Host "Original resource: $originalBackup"
    } else {
        Write-Host 'The Eiffel Tower resource fix is already installed.'
    }

    if ($oldPluginPresent) {
        if ($disabledPluginPresent) {
            [IO.File]::Delete($oldPlugin)
        } else {
            [IO.File]::Move($oldPlugin, $disabledPlugin)
        }
        Write-Host "Legacy ASI disabled: $disabledPlugin"
    }
} finally {
    try {
        if ($staged -and [IO.File]::Exists($staged)) {
            [IO.File]::Delete($staged)
        }
    } finally {
        if ($hasLock) {
            $mutex.ReleaseMutex()
        }
        $mutex.Dispose()
    }
}
