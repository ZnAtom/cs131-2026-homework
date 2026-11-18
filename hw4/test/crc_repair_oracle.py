"""Independent reference for crc_repair.oat; uses Python integer XOR."""


def remainder(word):
    for bit in range(15, 7, -1):
        if word & (1 << bit):
            word ^= 0x107 << (bit - 8)
    return word


def main():
    payload = b"Oat-v1!"
    seeds = [[3, 5, 7], [11, 13, 17]]
    restored = bytearray()
    error_sum = 0
    for i, byte in enumerate(payload):
        error_bit = (seeds[(i >> 1) & 1][i % 2] + i + 1) & 15
        error_sum += error_bit
        clean = (byte << 8) | remainder(byte << 8)
        corrupted = clean ^ (1 << error_bit)
        candidates = [
            corrupted ^ (1 << bit)
            for bit in range(16)
            if remainder(corrupted ^ (1 << bit)) == 0
        ]
        assert len(candidates) == 1
        restored.append(candidates[0] >> 8)

    assert restored == payload
    checksum = 0
    for byte in restored:
        checksum = (checksum * 33 + byte) & 2147483647
    print(f"CRC repair: {restored.decode()}|{remainder(0x1234)}|{error_sum}|{checksum}")


if __name__ == "__main__":
    main()
