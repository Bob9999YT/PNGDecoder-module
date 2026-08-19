-- PNGDecoder.lua
-- Only supports PNGs whose DEFLATE stream uses uncompressed ("stored") blocks,
-- i.e. produced with no real Deflate compression (q=0 / l=0 style params on
-- whatever resizing proxy you use, e.g. wsrv.nl).
--
-- Rewritten to decode straight into a Luau `buffer` of RGBA8 bytes, ready to
-- hand to EditableImage:WritePixelsBuffer(). This matters at higher
-- resolutions (e.g. 480x360 = ~690KB/frame raw) because table-indexed byte
-- arrays are far slower than `buffer` reads/writes and `buffer.copy`.

local PNGDecoder = {}

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_LOOKUP = {}
for i = 1, #B64_CHARS do
	B64_LOOKUP[B64_CHARS:byte(i)] = i - 1
end

-- Decodes base64 text directly into a buffer. Returns (buffer, byteLength).
local function base64Decode(data)
	local len = #data
	local out = buffer.create(math.floor(len * 3 / 4) + 4)
	local outPos = 0
	local bits, value = 0, 0

	for i = 1, len do
		local c = data:byte(i)
		if c == 61 then break end -- '=' padding
		local v = B64_LOOKUP[c]
		if v then
			value = (value * 64) + v
			bits += 6
			if bits >= 8 then
				bits -= 8
				buffer.writeu8(out, outPos, (value // (2 ^ bits)) % 256)
				outPos += 1
				value = value % (2 ^ bits)
			end
		end
	end

	return out, outPos
end

local function readU32BE(buf, pos)
	return buffer.readu8(buf, pos) * 16777216
		+ buffer.readu8(buf, pos + 1) * 65536
		+ buffer.readu8(buf, pos + 2) * 256
		+ buffer.readu8(buf, pos + 3)
end

-- Walks PNG chunks. Returns a single buffer with all IDAT bytes concatenated,
-- plus IHDR fields.
local function parseChunks(buf, bufLen)
	local pos = 8 -- skip 8-byte PNG signature (0-indexed)
	local idatSegments = {}
	local idatTotal = 0
	local width, height, colorType, bitDepth

	while pos < bufLen do
		local length = readU32BE(buf, pos)
		local ctype = string.char(
			buffer.readu8(buf, pos + 4),
			buffer.readu8(buf, pos + 5),
			buffer.readu8(buf, pos + 6),
			buffer.readu8(buf, pos + 7)
		)
		local dataStart = pos + 8

		if ctype == "IHDR" then
			width = readU32BE(buf, dataStart)
			height = readU32BE(buf, dataStart + 4)
			bitDepth = buffer.readu8(buf, dataStart + 8)
			colorType = buffer.readu8(buf, dataStart + 9)
		elseif ctype == "IDAT" then
			idatSegments[#idatSegments + 1] = { start = dataStart, len = length }
			idatTotal += length
		elseif ctype == "IEND" then
			break
		end

		pos = dataStart + length + 4 -- skip CRC
	end

	local idat = buffer.create(math.max(idatTotal, 1))
	local writePos = 0
	for _, seg in ipairs(idatSegments) do
		buffer.copy(idat, writePos, buf, seg.start, seg.len)
		writePos += seg.len
	end

	return idat, idatTotal, width, height, colorType, bitDepth
end

-- Minimal DEFLATE reader: only handles stored (uncompressed) blocks.
-- `expectedLen` is the exact scanline byte count derived from IHDR, so the
-- output buffer can be preallocated instead of grown.
local function inflateStored(idat, expectedLen)
	local byteIndex, bitIndex = 2, 0 -- skip 2-byte zlib header
	local out = buffer.create(expectedLen)
	local outPos = 0

	local function readBit()
		local byte = buffer.readu8(idat, byteIndex)
		local bit = (byte // (2 ^ bitIndex)) % 2
		bitIndex += 1
		if bitIndex == 8 then
			bitIndex = 0
			byteIndex += 1
		end
		return bit
	end

	local function readBits(n)
		local value, mult = 0, 1
		for _ = 1, n do
			value += readBit() * mult
			mult *= 2
		end
		return value
	end

	local function align()
		if bitIndex ~= 0 then
			bitIndex = 0
			byteIndex += 1
		end
	end

	local function readByte()
		local b = buffer.readu8(idat, byteIndex)
		byteIndex += 1
		return b
	end

	while true do
		local bfinal = readBit()
		local btype = readBits(2)
		if btype ~= 0 then
			error("PNGDecoder: block is compressed (BTYPE=" .. btype .. "). The source PNG must use stored/uncompressed Deflate blocks.")
		end
		align()
		local len = readByte() + readByte() * 256
		readByte(); readByte() -- NLEN, ignored

		buffer.copy(out, outPos, idat, byteIndex, len)
		byteIndex += len
		outPos += len

		if bfinal == 1 then break end
	end

	return out
end

local function paeth(a, b, c)
	local p = a + b - c
	local pa, pb, pc = math.abs(p - a), math.abs(p - b), math.abs(p - c)
	if pa <= pb and pa <= pc then return a
	elseif pb <= pc then return b
	else return c end
end

-- Unfilters scanlines and expands directly to an RGBA8 buffer sized
-- width*height*4, ready for EditableImage:WritePixelsBuffer.
local function unfilterToRGBA(raw, width, height, channels)
	local stride = width * channels
	local rgba = buffer.create(width * height * 4)

	local prevRow = nil
	local srcPos = 0

	for y = 1, height do
		local filterType = buffer.readu8(raw, srcPos)
		srcPos += 1

		local curRow = table.create(stride)

		for x = 1, stride do
			local rawByte = buffer.readu8(raw, srcPos)
			srcPos += 1

			local a = (x > channels) and curRow[x - channels] or 0
			local b = prevRow and prevRow[x] or 0
			local c = (prevRow and x > channels) and prevRow[x - channels] or 0

			local value
			if filterType == 0 then value = rawByte
			elseif filterType == 1 then value = (rawByte + a) % 256
			elseif filterType == 2 then value = (rawByte + b) % 256
			elseif filterType == 3 then value = (rawByte + (a + b) // 2) % 256
			elseif filterType == 4 then value = (rawByte + paeth(a, b, c)) % 256
			else error("PNGDecoder: unknown filter type " .. tostring(filterType)) end

			curRow[x] = value
		end

		local rowOut = (y - 1) * width * 4
		for x = 1, width do
			local i = (x - 1) * channels
			local r, g, b8, a8
			if channels == 1 then
				r, g, b8, a8 = curRow[i + 1], curRow[i + 1], curRow[i + 1], 255
			elseif channels == 2 then
				r, g, b8, a8 = curRow[i + 1], curRow[i + 1], curRow[i + 1], curRow[i + 2]
			elseif channels == 3 then
				r, g, b8, a8 = curRow[i + 1], curRow[i + 2], curRow[i + 3], 255
			else -- 4
				r, g, b8, a8 = curRow[i + 1], curRow[i + 2], curRow[i + 3], curRow[i + 4]
			end

			local o = rowOut + (x - 1) * 4
			buffer.writeu8(rgba, o, r)
			buffer.writeu8(rgba, o + 1, g)
			buffer.writeu8(rgba, o + 2, b8)
			buffer.writeu8(rgba, o + 3, a8)
		end

		prevRow = curRow
	end

	return rgba
end

-- Returns (rgbaBuffer, width, height). rgbaBuffer is a `buffer` of
-- width*height*4 bytes (R,G,B,A per pixel, row-major, top-left origin) —
-- pass it straight to EditableImage:WritePixelsBuffer(Vector2.zero, Vector2.new(width,height), rgbaBuffer).
function PNGDecoder.decode(base64String)
	local rawBytes, rawLen = base64Decode(base64String)
	local idat, idatLen, width, height, colorType, bitDepth = parseChunks(rawBytes, rawLen)

	if bitDepth ~= 8 then
		error("PNGDecoder: only 8-bit PNGs supported (got bit depth " .. tostring(bitDepth) .. ")")
	end

	local channels
	if colorType == 2 then channels = 3       -- RGB
	elseif colorType == 6 then channels = 4   -- RGBA
	elseif colorType == 0 then channels = 1   -- Grayscale
	elseif colorType == 4 then channels = 2   -- Grayscale+Alpha
	else error("PNGDecoder: unsupported color type " .. tostring(colorType)) end

	local stride = width * channels
	local expectedRawLen = height * (1 + stride)

	local raw = inflateStored(idat, expectedRawLen)
	local rgba = unfilterToRGBA(raw, width, height, channels)

	return rgba, width, height
end

return PNGDecoder
