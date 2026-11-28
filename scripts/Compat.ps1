# PocketGB compatibility pass.
# Runs after Prepare.ps1 has applied the display, performance and mGBA layers.
# Each source file is patched transactionally: if any anchor in a file is missing
# or ambiguous, that file is left unchanged and a warning is printed.
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$vendor = Join-Path $root "vendor/GameboySharp"
$marker = "PocketGB-compat-v1"
$utf8 = [System.Text.UTF8Encoding]::new($false)
$lf = [string][char]10
$crlf = ([string][char]13) + $lf
$script:Applied = 0
$script:Skipped = 0

function ConvertTo-FlexPattern([string]$Text) {
    $tokens = [regex]::Split($Text.Trim(), '\s+')
    return (($tokens | ForEach-Object { [regex]::Escape($_) }) -join '\s+')
}

function New-Patch([string]$Name, [string]$Old, [string]$New) {
    return [pscustomobject]@{ Name = $Name; Old = $Old; New = $New }
}

function Apply-Patches([string]$RelativePath, [object[]]$Patches) {
    $path = Join-Path $vendor $RelativePath
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Warning "[$RelativePath] not found - skipped."
        $script:Skipped++
        return
    }

    $raw = [System.IO.File]::ReadAllText($path)
    if ($raw.Contains($marker)) {
        Write-Host "[$RelativePath] already patched." -ForegroundColor DarkGray
        return
    }

    $hadCrlf = $raw.Contains($crlf)
    $text = $raw.Replace($crlf, $lf)

    foreach ($patch in $Patches) {
        $pattern = ConvertTo-FlexPattern $patch.Old
        $matches = [regex]::Matches($text, $pattern)
        if ($matches.Count -ne 1) {
            Write-Warning "[$RelativePath] patch '$($patch.Name)' matched $($matches.Count) time(s), expected exactly 1. File left unchanged."
            $script:Skipped++
            return
        }

        $match = $matches[0]
        $replacement = $patch.New.Replace($crlf, $lf)
        $text = $text.Substring(0, $match.Index) + $replacement + $text.Substring($match.Index + $match.Length)
    }

    $text = $text + $lf + "// $marker" + $lf
    if ($hadCrlf) { $text = $text.Replace($lf, $crlf) }
    [System.IO.File]::WriteAllText($path, $text, $utf8)
    Write-Host "[$RelativePath] $($Patches.Count) fixes applied." -ForegroundColor Green
    $script:Applied++
}

function Write-NewFile([string]$RelativePath, [string]$FileContent) {
    $path = Join-Path $vendor $RelativePath
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory)) {
        throw "Missing directory $directory. Did you clone the submodule recursively?"
    }

    if (Test-Path -LiteralPath $path) {
        $oldContent = [System.IO.File]::ReadAllText($path)
        if ($oldContent.Contains($marker)) {
            Write-Host "[$RelativePath] already patched." -ForegroundColor DarkGray
            return
        }
    }

    $normalized = $FileContent.Replace($crlf, $lf)
    [System.IO.File]::WriteAllText($path, $normalized, $utf8)
    Write-Host "[$RelativePath] written." -ForegroundColor Green
    $script:Applied++
}

if (-not (Test-Path -LiteralPath (Join-Path $vendor "Core/Ppu.cs"))) {
    throw "vendor/GameboySharp is empty. Clone with --recurse-submodules first."
}

# ================================================================================================
# 1. Joypad: proper falling-edge interrupt, no hot-path string allocations, neutral opposites
# ================================================================================================
$joypad = @'
using System.IO;

namespace GameboySharp
{
    internal class Joypad
    {
        private bool _up, _down, _left, _right;
        private bool _a, _b, _start, _select;
        private byte _p1Register = 0xCF;
        private readonly Cpu _cpu;

        public Joypad(Cpu cpu)
        {
            _cpu = cpu;
        }

        public void Reset()
        {
            _up = _down = _left = _right = false;
            _a = _b = _start = _select = false;
            _p1Register = 0xCF;
        }

        private byte SelectedLines()
        {
            byte lines = 0x0F;

            if ((_p1Register & 0x10) == 0)
            {
                if (_right) lines &= 0x0E;
                if (_left) lines &= 0x0D;
                if (_up) lines &= 0x0B;
                if (_down) lines &= 0x07;
            }

            if ((_p1Register & 0x20) == 0)
            {
                if (_a) lines &= 0x0E;
                if (_b) lines &= 0x0D;
                if (_select) lines &= 0x0B;
                if (_start) lines &= 0x07;
            }

            return lines;
        }

        private void RaiseIfFalling(byte before, byte after)
        {
            if (((before & ~after) & 0x0F) != 0)
                _cpu.RequestInterrupt(Cpu.Interrupt.Joypad);
        }

        public void WriteP1(byte value)
        {
            byte before = SelectedLines();
            _p1Register = (byte)((_p1Register & 0xCF) | (value & 0x30));
            RaiseIfFalling(before, SelectedLines());
        }

        public byte ReadP1()
        {
            return (byte)((_p1Register & 0xF0) | SelectedLines());
        }

        public void SetButtonStates(bool up, bool down, bool left, bool right,
                                    bool a, bool b, bool select, bool start)
        {
            byte before = SelectedLines();

            // Opposite physical directions cannot be held together on a D-pad.
            if (left && right) { left = false; right = false; }
            if (up && down) { up = false; down = false; }

            _up = up;
            _down = down;
            _left = left;
            _right = right;
            _a = a;
            _b = b;
            _select = select;
            _start = start;

            RaiseIfFalling(before, SelectedLines());
        }

        public void SaveState(BinaryWriter writer)
        {
            writer.Write(_p1Register);
            writer.Write(_up); writer.Write(_down); writer.Write(_left); writer.Write(_right);
            writer.Write(_a); writer.Write(_b); writer.Write(_start); writer.Write(_select);
        }

        public void LoadState(BinaryReader reader)
        {
            _p1Register = reader.ReadByte();
            _up = reader.ReadBoolean(); _down = reader.ReadBoolean(); _left = reader.ReadBoolean(); _right = reader.ReadBoolean();
            _a = reader.ReadBoolean(); _b = reader.ReadBoolean(); _start = reader.ReadBoolean(); _select = reader.ReadBoolean();
        }

        public void DebugRender()
        {
            // P1 is read on hot CPU paths; keep debug rendering allocation-free.
        }
    }
}
// PocketGB-compat-v1
'@
$joypadPath = Join-Path $vendor "Core/Joypad.cs"
if (-not (Test-Path -LiteralPath $joypadPath)) { throw "Missing expected upstream source file: $joypadPath" }
Write-NewFile "Core/Joypad.cs" $joypad

# ================================================================================================
# 2. MBC1: real banking modes, MBC1M multicart wiring and preserved save-state layout
# ================================================================================================
$mbc1 = @'
using System;
using System.IO;
using Serilog;

namespace GameboySharp
{
    /// <summary>MBC1 and MBC1M multicart banking.</summary>
    public class Mbc1 : IMbc
    {
        private static readonly byte[] NintendoLogo =
            { 0xCE, 0xED, 0x66, 0x66, 0xCC, 0x0D, 0x00, 0x0B, 0x03, 0x73, 0x00, 0x83, 0x00, 0x0C, 0x00, 0x0D };

        private readonly byte[] _romData;
        private readonly byte[] _ramData;
        private readonly int _romBankCount;
        private readonly bool _hasBattery;
        private readonly bool _multicart;
        private readonly int _lowBankMask;
        private readonly int _upperShift;

        private bool _ramEnabled;
        private int _bank1 = 1;
        private int _bank2;
        private bool _mode;

        public bool IsRamEnabled => _ramEnabled;
        public int CurrentRomBank => HighBank();
        public int CurrentRamBank => RamBank();
        public bool HasBattery => _hasBattery;

        public Mbc1(byte[] romData, int ramSize, bool hasBattery = false)
        {
            _romData = romData ?? throw new ArgumentNullException(nameof(romData));
            _hasBattery = hasBattery;
            _romBankCount = Math.Max(2, _romData.Length / 0x4000);
            _multicart = DetectMulticart(_romData);
            _lowBankMask = _multicart ? 0x0F : 0x1F;
            _upperShift = _multicart ? 4 : 5;

            if (ramSize > 0)
            {
                _ramData = new byte[ramSize];
                Array.Fill(_ramData, (byte)0xFF);
            }
            else
            {
                _ramData = Array.Empty<byte>();
            }

            Log.Information("MBC1 initialized: ROM={RomKb}KB ({Banks} banks), RAM={RamKb}KB, multicart={Multi}",
                _romData.Length / 1024, _romBankCount, ramSize / 1024, _multicart);
        }

        private static bool HasLogoAt(byte[] rom, int offset)
        {
            if (offset + NintendoLogo.Length > rom.Length) return false;
            for (int i = 0; i < NintendoLogo.Length; i++)
                if (rom[offset + i] != NintendoLogo[i]) return false;
            return true;
        }

        private static bool DetectMulticart(byte[] rom)
        {
            if (rom.Length != 0x100000) return false;
            int hits = 0;
            for (int bank = 0x10; bank <= 0x30; bank += 0x10)
                if (HasLogoAt(rom, bank * 0x4000 + 0x104)) hits++;
            return hits >= 2;
        }

        private int HighBank()
        {
            int bank = _mode ? (_bank1 & _lowBankMask) : ((_bank2 << _upperShift) | (_bank1 & _lowBankMask));
            return bank % _romBankCount;
        }

        private int LowBank()
        {
            return _mode ? ((_bank2 << _upperShift) % _romBankCount) : 0;
        }

        private int RamBank()
        {
            return _mode ? _bank2 : 0;
        }

        public byte ReadRom(ushort address)
        {
            int bank = address < 0x4000 ? LowBank() : HighBank();
            int offset = (bank * 0x4000) + (address & 0x3FFF);
            return offset < _romData.Length ? _romData[offset] : (byte)0xFF;
        }

        public void WriteRom(ushort address, byte value)
        {
            if (address < 0x2000)
            {
                _ramEnabled = (value & 0x0F) == 0x0A;
            }
            else if (address < 0x4000)
            {
                _bank1 = value & _lowBankMask;
                if (_bank1 == 0) _bank1 = 1;
            }
            else if (address < 0x6000)
            {
                _bank2 = value & 0x03;
            }
            else if (address < 0x8000)
            {
                _mode = (value & 0x01) != 0;
            }
        }

        private int RamOffset(ushort address)
        {
            return ((RamBank() * 0x2000) + (address & 0x1FFF)) % _ramData.Length;
        }

        public byte ReadRam(ushort address)
        {
            if (!_ramEnabled || _ramData.Length == 0) return 0xFF;
            return _ramData[RamOffset(address)];
        }

        public void WriteRam(ushort address, byte value)
        {
            if (!_ramEnabled || _ramData.Length == 0) return;
            _ramData[RamOffset(address)] = value;
        }

        public byte[] GetRam() => _ramData;

        public void SetRam(byte[] data)
        {
            if (data == null || _ramData.Length == 0) return;
            Array.Copy(data, _ramData, Math.Min(data.Length, _ramData.Length));
        }

        // Retain the upstream MBC1 field types and order: bool, int, int, bool, length, RAM.
        public void SaveState(BinaryWriter writer)
        {
            writer.Write(_ramEnabled);
            writer.Write((_bank2 << _upperShift) | (_bank1 & _lowBankMask));
            writer.Write(_mode ? _bank2 : 0);
            writer.Write(_mode);
            writer.Write(_ramData.Length);
            writer.Write(_ramData);
        }

        public void LoadState(BinaryReader reader)
        {
            _ramEnabled = reader.ReadBoolean();
            int romBank = reader.ReadInt32();
            int ramBank = reader.ReadInt32();
            _mode = reader.ReadBoolean();

            _bank1 = romBank & _lowBankMask;
            if (_bank1 == 0) _bank1 = 1;
            _bank2 = _mode ? (ramBank & 0x03) : ((romBank >> _upperShift) & 0x03);

            int ramLength = reader.ReadInt32();
            byte[] data = reader.ReadBytes(ramLength);
            SetRam(data);
        }
    }
}
// PocketGB-compat-v1
'@
Write-NewFile "Storage/Mbc1.cs" $mbc1

# ================================================================================================
# 3. Hudson HuC1: correct RAM-enable and infrared modes
# ================================================================================================
$huc1 = @'
using System;
using System.IO;
using Serilog;

namespace GameboySharp
{
    /// <summary>Hudson HuC1 with MBC1-style ROM/RAM banking and infrared mode.</summary>
    public class HuC1 : IMbc
    {
        private readonly byte[] _romData;
        private readonly byte[] _ramData;
        private readonly int _romBankCount;
        private bool _ramEnabled;
        private bool _irMode;
        private int _romBank = 1;
        private int _ramBank;

        public bool IsRamEnabled => _ramEnabled && !_irMode;
        public int CurrentRomBank => _romBank % _romBankCount;
        public int CurrentRamBank => _ramBank;
        public bool HasBattery => true;

        public HuC1(byte[] romData, int ramSize)
        {
            _romData = romData ?? throw new ArgumentNullException(nameof(romData));
            _romBankCount = Math.Max(2, _romData.Length / 0x4000);
            if (ramSize > 0)
            {
                _ramData = new byte[ramSize];
                Array.Fill(_ramData, (byte)0xFF);
            }
            else
            {
                _ramData = Array.Empty<byte>();
            }

            Log.Information("HuC1 initialized: ROM={RomKb}KB, RAM={RamKb}KB",
                _romData.Length / 1024, ramSize / 1024);
        }

        public byte ReadRom(ushort address)
        {
            int bank = address < 0x4000 ? 0 : (_romBank % _romBankCount);
            int offset = (bank * 0x4000) + (address & 0x3FFF);
            return offset < _romData.Length ? _romData[offset] : (byte)0xFF;
        }

        public void WriteRom(ushort address, byte value)
        {
            if (address < 0x2000)
            {
                byte mode = (byte)(value & 0x0F);
                _ramEnabled = mode == 0x0A;
                _irMode = mode == 0x0E;
            }
            else if (address < 0x4000)
            {
                _romBank = value & 0x3F;
                if (_romBank == 0) _romBank = 1;
            }
            else if (address < 0x6000)
            {
                _ramBank = value & 0x03;
            }
        }

        private int RamOffset(ushort address)
        {
            return ((_ramBank * 0x2000) + (address & 0x1FFF)) % _ramData.Length;
        }

        public byte ReadRam(ushort address)
        {
            if (_irMode) return 0xC0;
            if (!_ramEnabled || _ramData.Length == 0) return 0xFF;
            return _ramData[RamOffset(address)];
        }

        public void WriteRam(ushort address, byte value)
        {
            if (!_ramEnabled || _irMode || _ramData.Length == 0) return;
            _ramData[RamOffset(address)] = value;
        }

        public byte[] GetRam() => _ramData;

        public void SetRam(byte[] data)
        {
            if (data == null || _ramData.Length == 0) return;
            Array.Copy(data, _ramData, Math.Min(data.Length, _ramData.Length));
        }

        public void SaveState(BinaryWriter writer)
        {
            writer.Write(_ramEnabled);
            writer.Write(_irMode);
            writer.Write(_romBank);
            writer.Write(_ramBank);
            writer.Write(_ramData.Length);
            writer.Write(_ramData);
        }

        public void LoadState(BinaryReader reader)
        {
            _ramEnabled = reader.ReadBoolean();
            _irMode = reader.ReadBoolean();
            _romBank = reader.ReadInt32();
            _ramBank = reader.ReadInt32();
            int ramLength = reader.ReadInt32();
            byte[] data = reader.ReadBytes(ramLength);
            SetRam(data);
        }
    }
}
// PocketGB-compat-v1
'@
Write-NewFile "Storage/HuC1.cs" $huc1

# ================================================================================================
# 4. Plain ROM + RAM cartridges (types 0x08 and 0x09)
# ================================================================================================
$romram = @'
using System;
using System.IO;

namespace GameboySharp
{
    /// <summary>Plain ROM with external RAM and no bank controller (cartridge types 0x08 and 0x09).</summary>
    public class RomRam : IMbc
    {
        private readonly byte[] _romData;
        private readonly byte[] _ramData;
        private readonly bool _hasBattery;

        public bool IsRamEnabled => _ramData.Length > 0;
        public int CurrentRomBank => 1;
        public int CurrentRamBank => 0;
        public bool HasBattery => _hasBattery;

        public RomRam(byte[] romData, int ramSize, bool hasBattery)
        {
            _romData = romData ?? throw new ArgumentNullException(nameof(romData));
            _hasBattery = hasBattery;
            if (ramSize > 0)
            {
                _ramData = new byte[ramSize];
                Array.Fill(_ramData, (byte)0xFF);
            }
            else
            {
                _ramData = Array.Empty<byte>();
            }
        }

        public byte ReadRom(ushort address)
        {
            return address < _romData.Length ? _romData[address] : (byte)0xFF;
        }

        public void WriteRom(ushort address, byte value)
        {
            // Plain ROM/RAM cartridges have no mapper registers.
        }

        public byte ReadRam(ushort address)
        {
            int offset = address - 0xA000;
            return offset >= 0 && offset < _ramData.Length ? _ramData[offset] : (byte)0xFF;
        }

        public void WriteRam(ushort address, byte value)
        {
            int offset = address - 0xA000;
            if (offset >= 0 && offset < _ramData.Length) _ramData[offset] = value;
        }

        public byte[] GetRam() => _ramData;

        public void SetRam(byte[] data)
        {
            if (data == null || _ramData.Length == 0) return;
            Array.Copy(data, _ramData, Math.Min(data.Length, _ramData.Length));
        }

        public void SaveState(BinaryWriter writer)
        {
            writer.Write(_ramData.Length);
            writer.Write(_ramData);
        }

        public void LoadState(BinaryReader reader)
        {
            int ramLength = reader.ReadInt32();
            byte[] data = reader.ReadBytes(ramLength);
            SetRam(data);
        }
    }
}
// PocketGB-compat-v1
'@
Write-NewFile "Storage/RomRam.cs" $romram

# ================================================================================================
# 5. Emulator: CGB boot banks and CPU-clock timer in double-speed mode
# ================================================================================================
Apply-Patches "Emulator.cs" @(
    (New-Patch 'VBK boot value selects VRAM bank 0' 'Mmu.WriteByte(IORegisters.VBK, 0xFF);' 'Mmu.WriteByte(IORegisters.VBK, 0x00);'),
    (New-Patch 'SVBK boot value selects WRAM bank 1' 'Mmu.WriteByte(IORegisters.SVBK, 0xFF);' 'Mmu.WriteByte(IORegisters.SVBK, 0x01);'),
    (New-Patch 'timer follows the doubled CPU clock' 'Timer.Tick(machineCycles);' 'Timer.Tick(cycles); // DIV and TIMA follow CPU T-cycles in CGB double-speed mode.')
)

# ================================================================================================
# 6. RomHeader: CGB compatible flag uses bit 7
# ================================================================================================
Apply-Patches "Core/RomHeader.cs" @(
    (New-Patch 'CGB flag bit 7' '0xC0 => "CGB Only",' '0xC0 => "CGB Only", var cgbBits when (cgbBits & 0x80) != 0 => "CGB Compatible",')
)

# ================================================================================================
# 7. MMU: IE register, echo-page DMA, HDMA wrap, new cartridge types and ROM padding
# ================================================================================================
$mmuIeOld = @'
if (address == INTERRUPT_ENABLE)
            {
                return _memory[address];
            }
'@
$mmuIeNew = @'
if (address == INTERRUPT_ENABLE)
            {
                return _cpu.ie_register; // IE is owned by the CPU interrupt unit.
            }
'@

$mmuMbcNew = @'
case 0x08: // ROM + RAM
                    return new RomRam(romData, ramSize, hasBattery: false);

                case 0x09: // ROM + RAM + Battery
                    return new RomRam(romData, ramSize, hasBattery: true);

                case 0xFF: // HuC1 + RAM + Battery
                    return new HuC1(romData, ramSize);

                case 0x00: // ROM ONLY
'@

$mmuPadMethod = @'
private static byte[] PadRomToPowerOfTwo(byte[] romData)
        {
            // Round trimmed dumps up to complete ROM banks; unprovided bytes read as open bus.
            const int maximumPaddedSize = 128 * 1024 * 1024;
            int size = 0x8000;
            while (size < romData.Length && size < maximumPaddedSize)
                size <<= 1;
            if (size < romData.Length)
                throw new InvalidDataException("ROM image exceeds the supported padding limit.");
            if (size == romData.Length) return romData;

            byte[] padded = new byte[size];
            Array.Copy(romData, padded, romData.Length);
            for (int i = romData.Length; i < size; i++) padded[i] = 0xFF;
            return padded;
        }

        private IMbc CreateMbc(byte cartridgeType, byte[] romData, int ramSize)
'@

$mmuPadCall = 'romData = PadRomToPowerOfTwo(romData);' + $lf + '            // Create appropriate MBC based on cartridge type'

Apply-Patches "Core/Mmu.cs" @(
    (New-Patch 'IE register read' $mmuIeOld $mmuIeNew),
    (New-Patch 'OAM DMA maps E000-FDFF echo pages to C000-DDFF' 'ushort sourceAddress = (ushort)(dmaValue << 8);' 'if (dmaValue >= 0xE0 && dmaValue <= 0xFD) dmaValue = (byte)(dmaValue - 0x20); ushort sourceAddress = (ushort)(dmaValue << 8);'),
    (New-Patch 'HDMA destination wraps inside VRAM' '_hdmaDestination++;' '_hdmaDestination = (ushort)(0x8000 | ((_hdmaDestination + 1) & 0x1FFF));'),
    (New-Patch 'unusable memory reads are silent' 'Log.Warning($"ReadByte: Address {address:X4} unusable");' '/* FEA0-FEFF is unusable; return 0xFF without logging every read. */'),
    (New-Patch 'plain RAM and HuC1 cartridge types' 'case 0x00: // ROM ONLY' $mmuMbcNew),
    (New-Patch 'pad truncated ROM banks before mapper construction' '// Create appropriate MBC based on cartridge type' $mmuPadCall),
    (New-Patch 'ROM padding helper' 'private IMbc CreateMbc(byte cartridgeType, byte[] romData, int ramSize)' $mmuPadMethod)
)

# ================================================================================================
# 8. MBC3: edge-triggered RTC latch, MBC30 banking and zero-RAM safety
# ================================================================================================
$latchOld = @'
if (value == 0x00)
                {
                    _rtcLatched = false;
                }
                else if (value == 0x01)
                {
                    _rtcLatched = true;
                    UpdateRtcRegisters();
                    Log.Debug("MBC3: RTC latched");
                }
'@

$latchNew = @'
if (value == 0x00)
                {
                    _rtcLatched = false;
                }
                else if (value == 0x01 && _latchPrev == 0x00)
                {
                    LatchRtcNow(); // Snapshot only on the 0 -> 1 edge.
                }
                _latchPrev = value;
'@

$latchMethod = @'
private void LatchRtcNow()
        {
            var elapsed = DateTime.Now - _rtcBaseTime;
            long totalSeconds = (long)elapsed.TotalSeconds;
            if (totalSeconds < 0) totalSeconds = 0;

            _rtcSeconds = (byte)(totalSeconds % 60);
            _rtcMinutes = (byte)((totalSeconds / 60) % 60);
            _rtcHours = (byte)((totalSeconds / 3600) % 24);
            long totalDays = totalSeconds / 86400;
            _rtcDaysLow = (byte)(totalDays & 0xFF);
            _rtcDaysHigh = (byte)((totalDays >> 8) & 0x01);
            _rtcLatched = true;
        }

        private void UpdateRtcRegisters()
'@

$mbc3LatchField = 'private bool _rtcLatched = false;' + $lf + '        private byte _latchPrev = 0xFF;'
$mbc3LoadState = 'SetRam(ram);' + $lf + '            _latchPrev = 0xFF;'

Apply-Patches "Storage/Mbc3.cs" @(
    (New-Patch 'remember previous RTC latch write' 'private bool _rtcLatched = false;' $mbc3LatchField),
    (New-Patch 'RTC latch requires a 0-to-1 edge' $latchOld $latchNew),
    (New-Patch 'edge-triggered RTC snapshot helper' 'private void UpdateRtcRegisters()' $latchMethod),
    (New-Patch 'reset transient RTC latch edge after state load' 'SetRam(ram);' $mbc3LoadState),
    (New-Patch 'MBC30 supports 8-bit ROM bank register' 'int bankNumber = value & 0x7F; // 7 bits for ROM bank' 'int bankNumber = value & (_romBankCount > 128 ? 0xFF : 0x7F); // MBC30 has an 8-bit bank register.'),
    (New-Patch 'MBC30 supports eight RAM banks' 'if (bankNumber <= 0x03)' 'if (bankNumber <= (_ramBankCount > 4 ? 0x07 : 0x03))'),
    (New-Patch 'MBC3 RAM selection avoids modulo zero' '_ramBankNumber = _ramBankNumber % _ramBankCount;' '_ramBankNumber = _ramBankCount > 0 ? (_ramBankNumber % _ramBankCount) : 0;')
)

# ================================================================================================
# 9. MBC5: prevent division by zero for cartridges without external RAM
# ================================================================================================
Apply-Patches "Storage/Mbc5.cs" @(
    (New-Patch 'MBC5 RAM selection avoids modulo zero' 'if (_ramBankNumber >= _ramBankCount)' 'if (_ramBankCount > 0 && _ramBankNumber >= _ramBankCount)')
)

# ================================================================================================
# 10. PPU: LCD transitions, combined STAT line, sprite ownership and allocation reduction
# ================================================================================================
$lcdcOld = @'
public void WriteLCDC(byte value)
        {
            _lcdc = value;
            if ((value & 0x80) == 0)
            {
                _ly = 0;
                _windowLineCounter = 0;
                SetPpuMode((byte)PpuMode.VBlank);
            }
        }
'@

$lcdcNew = @'
public void WriteLCDC(byte value)
        {
            bool wasOn = (_lcdc & 0x80) != 0;
            bool nowOn = (value & 0x80) != 0;
            _lcdc = value;

            if (wasOn && !nowOn)
            {
                _ly = 0;
                _windowLineCounter = 0;
                _cyclesCounter = 0;
                _currentMode = PpuMode.HBlank;
                _stat = (byte)(_stat & ~0x03);
                _statLine = false;
                _lineZeroAfterEnable = false;
            }
            else if (!wasOn && nowOn)
            {
                _ly = 0;
                _windowLineCounter = 0;
                _cyclesCounter = 0;
                _currentMode = PpuMode.HBlank;
                _stat = (byte)(_stat & ~0x03);
                _lineZeroAfterEnable = true;
                _statLine = false;
                CheckLyLyc();
            }
        }
'@

$hblankNew = @'
case (byte)PpuMode.HBlank:
                    if (_lineZeroAfterEnable)
                    {
                        if (_cyclesCounter >= 80)
                        {
                            _cyclesCounter -= 80;
                            _lineZeroAfterEnable = false;
                            SetPpuMode((byte)PpuMode.PixelTransfer);
                        }
                        break;
                    }
                    if (_cyclesCounter >= HBlankCycles)
'@

$statLineMethod = @'
private void UpdateStatLine()
        {
            // STAT sources share one physical line; interrupt only on its low-to-high transition.
            if ((_lcdc & 0x80) == 0)
            {
                _statLine = false;
                return;
            }

            int mode = _stat & 0x03;
            bool line =
                ((_stat & 0x08) != 0 && mode == 0) ||
                ((_stat & 0x10) != 0 && mode == 1) ||
                ((_stat & 0x20) != 0 && mode == 2) ||
                ((_stat & 0x40) != 0 && (_stat & 0x04) != 0);

            if (line && !_statLine)
                _cpu.RequestInterrupt(Cpu.Interrupt.LcdStat);

            _statLine = line;
        }

        private void CheckLyLyc()
'@

$sortOld = @'
spritesOnLine.Sort((a,b) => {
                    int result = a.X.CompareTo(b.X);
                    return result;
                });
'@

$sortNew = @'
// Stable sort: equal-X sprites retain OAM order. List.Sort is not stable.
                for (int si = 1; si < spritesOnLine.Count; si++)
                {
                    var key = spritesOnLine[si];
                    int sj = si - 1;
                    while (sj >= 0 && spritesOnLine[sj].X > key.X)
                    {
                        spritesOnLine[sj + 1] = spritesOnLine[sj];
                        sj--;
                    }
                    spritesOnLine[sj + 1] = key;
                }
'@

$gbcClaimNew = @'
if (colorId != 0 && !_spriteClaimed[screenX]) // Color 0 is transparent for sprites.
                        {
                            _spriteClaimed[screenX] = true; // Highest-priority OAM sprite owns this pixel even if BG hides it.
'@

$ppuNewFields = @'
private int _windowLineCounter = 0;
        private bool _statLine;
        private bool _lineZeroAfterEnable;
        private readonly byte[] _bgLinePriorities = new byte[160];
        private readonly byte[] _bgLineColorIndices = new byte[160];
        private readonly uint[] _lineBuffer = new uint[160];
        private readonly bool[] _spriteClaimed = new bool[160];
        private readonly List<SpriteInfo> _spriteScratch = new List<SpriteInfo>(10);
'@

$ppuResetFields = '_currentMode = PpuMode.OamScan;' + $lf + '            _windowLineCounter = 0;' + $lf + '            _statLine = false;' + $lf + '            _lineZeroAfterEnable = false;' + $lf + '            _bcps = 0x00;'
$ppuLoadFlags = 'ReadExactly(reader, _spritePaletteRam);' + $lf + '            _statLine = false;' + $lf + '            _lineZeroAfterEnable = false;'
$dmgSpriteClaim = 'finalColor = GetDmgColor(spriteColorId, spritePalette);' + $lf + '                                }' + $lf + '                                break;' + $lf + '                            }'
$gbcSpriteReset = 'var spritesOnLine = FindSpritesOnLine(_ly);' + $lf + '                Array.Clear(_spriteClaimed, 0, _spriteClaimed.Length);'

Apply-Patches "Core/Ppu.cs" @(
    (New-Patch 'reusable scanline buffers and sprite list' 'private int _windowLineCounter = 0;' $ppuNewFields),
    (New-Patch 'reset transient PPU state' '_currentMode = PpuMode.OamScan; _windowLineCounter = 0; _bcps = 0x00;' $ppuResetFields),
    (New-Patch 'clear transient flags after state load' 'ReadExactly(reader, _spritePaletteRam);' $ppuLoadFlags),
    (New-Patch 'proper LCD disable and re-enable transitions' $lcdcOld $lcdcNew),
    (New-Patch 'STAT write re-evaluates shared line' 'public void WriteSTAT(byte value) => _stat = (byte)((_stat & 0b00000111) | (value & 0b11111000));' 'public void WriteSTAT(byte value) { _stat = (byte)((_stat & 0b00000111) | (value & 0b11111000)); UpdateStatLine(); }'),
    (New-Patch 'freeze PPU dot counter while LCD is off' 'if ((_lcdc & 0b10000000) == 0) return; // LCD Disabled' 'if ((_lcdc & 0b10000000) == 0) { _cyclesCounter = 0; return; } // LCD Disabled'),
    (New-Patch 'first scanline after LCD is enabled' 'case (byte)PpuMode.HBlank: if (_cyclesCounter >= HBlankCycles)' $hblankNew),
    (New-Patch 'LYC source uses combined STAT line' 'if (!prev && now && (_stat & 0b0100_0000) != 0) { _cpu.RequestInterrupt(Cpu.Interrupt.LcdStat); }' '_ = prev; UpdateStatLine();'),
    (New-Patch 'mode source uses combined STAT line' 'if (requestStat) { _cpu.RequestInterrupt(Cpu.Interrupt.LcdStat); }' '_ = requestStat; UpdateStatLine();'),
    (New-Patch 'shared STAT interrupt-line evaluator' 'private void CheckLyLyc()' $statLineMethod),
    (New-Patch 'X=0 sprites still consume a scanline slot' 'if (spriteY == 0 || spriteY >= 160 + 16 || spriteX == 0) continue;' 'if (spriteY == 0 || spriteY >= 160 + 16) continue;'),
    (New-Patch '10-sprite limit applies in DMG and GBC' 'if (_isGbcMode) { // In GBC mode, we can fetch up to 10 sprites. if (spritesOnLine.Count >= 10) break; }' 'if (spritesOnLine.Count >= 10) break;'),
    (New-Patch 'stable DMG equal-X sprite ordering' $sortOld $sortNew),
    (New-Patch 'reuse scanline sprite list' 'var spritesOnLine = new List<SpriteInfo>(); int spriteHeight = (_lcdc & 0x04) != 0 ? 16 : 8;' '_spriteScratch.Clear(); var spritesOnLine = _spriteScratch; int spriteHeight = (_lcdc & 0x04) != 0 ? 16 : 8;'),
    (New-Patch 'first opaque DMG sprite claims pixel even behind BG' 'finalColor = GetDmgColor(spriteColorId, spritePalette); break; } }' $dmgSpriteClaim),
    (New-Patch 'GBC sprite loop iterates in OAM priority order' 'for (int i = spritesOnLine.Count - 1; i >= 0; i--)' 'for (int i = 0; i < spritesOnLine.Count; i++)'),
    (New-Patch 'clear GBC sprite pixel ownership per line' 'var spritesOnLine = FindSpritesOnLine(_ly);' $gbcSpriteReset),
    (New-Patch 'first opaque GBC sprite claims each pixel' 'if (colorId != 0) // Color 0 is transparent for sprites {' $gbcClaimNew),
    (New-Patch 'reuse GBC BG priority array' 'byte[] bgLinePriorities = new byte[160];' 'byte[] bgLinePriorities = _bgLinePriorities; Array.Clear(bgLinePriorities, 0, 160);'),
    (New-Patch 'reuse GBC BG color-index array' 'byte[] bgLineColorIndices = new byte[160];' 'byte[] bgLineColorIndices = _bgLineColorIndices; Array.Clear(bgLineColorIndices, 0, 160);'),
    (New-Patch 'reuse GBC rendered line array' 'uint[] lineBuffer = new uint[160];' 'uint[] lineBuffer = _lineBuffer;')
)

# ================================================================================================
# 11. Focused regression tests for mapper, save-state, no-RAM and joypad behaviour
# ================================================================================================
$testDirectory = Join-Path $vendor "GameboySharp.Tests/StorageTests"
if (Test-Path -LiteralPath $testDirectory) {
    $tests = @'
using System.IO;
using GameboySharp;
using Xunit;

namespace GameboySharp.Tests.StorageTests;

public sealed class CompatibilityPassTests
{
    [Fact]
    public void Mbc1ModeSwitchMapsBothRomWindowsAndRamBank()
    {
        byte[] rom = new byte[128 * 0x4000];
        for (int bank = 0; bank < 128; bank++)
            rom[bank * 0x4000] = (byte)bank;

        var mbc = new Mbc1(rom, 4 * 0x2000);
        mbc.WriteRom(0x2000, 0x02);
        mbc.WriteRom(0x4000, 0x01);
        Assert.Equal(34, mbc.CurrentRomBank);
        Assert.Equal((byte)34, mbc.ReadRom(0x4000));

        mbc.WriteRom(0x6000, 0x01);
        mbc.WriteRom(0x4000, 0x02);
        Assert.Equal(2, mbc.CurrentRomBank);
        Assert.Equal((byte)64, mbc.ReadRom(0x0000));
        Assert.Equal((byte)2, mbc.ReadRom(0x4000));
        Assert.Equal(2, mbc.CurrentRamBank);
    }

    [Fact]
    public void Mbc1SaveStateRoundTripsBankModeAndRam()
    {
        byte[] rom = new byte[128 * 0x4000];
        var source = new Mbc1(rom, 4 * 0x2000);
        source.WriteRom(0x0000, 0x0A);
        source.WriteRom(0x6000, 0x01);
        source.WriteRom(0x4000, 0x02);
        source.WriteRam(0xA000, 0x5A);

        using var stream = new MemoryStream();
        using (var writer = new BinaryWriter(stream, System.Text.Encoding.UTF8, leaveOpen: true))
            source.SaveState(writer);

        stream.Position = 0;
        var restored = new Mbc1(rom, 4 * 0x2000);
        using (var reader = new BinaryReader(stream, System.Text.Encoding.UTF8, leaveOpen: true))
            restored.LoadState(reader);

        Assert.Equal(2, restored.CurrentRamBank);
        Assert.Equal((byte)0x5A, restored.ReadRam(0xA000));
    }

    [Fact]
    public void Mbc3WithoutRamCanSelectBanksWithoutDividingByZero()
    {
        var mbc = new Mbc3(new byte[0x8000], 0);
        mbc.WriteRom(0x0000, 0x0A);
        mbc.WriteRom(0x4000, 0x03);
        Assert.Equal((byte)0xFF, mbc.ReadRam(0xA000));
    }

    [Fact]
    public void Mbc5WithoutRamCanSelectBanksWithoutDividingByZero()
    {
        var mbc = new Mbc5(new byte[0x8000], 0);
        mbc.WriteRom(0x0000, 0x0A);
        mbc.WriteRom(0x4000, 0x0F);
        Assert.Equal((byte)0xFF, mbc.ReadRam(0xA000));
    }

    [Fact]
    public void JoypadCancelsOppositeDirectionsAndRaisesInterrupt()
    {
        var cpu = new Cpu(null);
        var joypad = new Joypad(cpu);

        joypad.WriteP1(0x20); // Select direction keys.
        joypad.SetButtonStates(false, false, false, true, false, false, false, false);
        Assert.Equal(0x0E, joypad.ReadP1() & 0x0F);
        Assert.NotEqual(0, cpu.if_register & 0x10);

        joypad.SetButtonStates(false, false, true, true, false, false, false, false);
        Assert.Equal(0x0F, joypad.ReadP1() & 0x0F);
    }
}
'@
    Write-NewFile "GameboySharp.Tests/StorageTests/CompatibilityPassTests.cs" $tests
}
else {
    Write-Warning "GameboySharp.Tests/StorageTests was not found; compatibility changes will still be built."
    $script:Skipped++
}

Write-Host ""
Write-Host "PocketGB compatibility pass finished: $($script:Applied) item(s) applied, $($script:Skipped) skipped." -ForegroundColor Cyan
if ($script:Skipped -gt 0) {
    Write-Host "Review the warnings above. Files with failed anchors were left unchanged." -ForegroundColor Yellow
}
