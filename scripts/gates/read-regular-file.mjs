import { closeSync, constants, fstatSync, openSync, readSync } from "node:fs";

export function readRegular(file, maximum, label, consume, { allowEmpty = false } = {}) {
  let fd;
  try {
    fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const before = fstatSync(fd, { bigint: true });
    if (!before.isFile() || (!allowEmpty && before.size === 0n) || before.size > BigInt(maximum)) {
      throw new Error(`${label}: expected a bounded regular file`);
    }
    let remaining = Number(before.size);
    const buffer = Buffer.allocUnsafe(Math.min(remaining, 64 * 1024));
    while (remaining > 0) {
      const count = readSync(fd, buffer, 0, Math.min(remaining, buffer.length), null);
      if (count <= 0) throw new Error(`${label}: file changed while it was read`);
      consume(buffer.subarray(0, count));
      remaining -= count;
    }
    const after = fstatSync(fd, { bigint: true });
    if (after.size !== before.size || after.mtimeNs !== before.mtimeNs || after.ctimeNs !== before.ctimeNs) {
      throw new Error(`${label}: file changed while it was read`);
    }
  } catch (error) {
    if (error.code) throw new Error(`${label}: ${error.code}`);
    throw error;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

export function readBounded(file, maximum, label, options) {
  const chunks = [];
  readRegular(file, maximum, label, (bytes) => chunks.push(Buffer.from(bytes)), options);
  return Buffer.concat(chunks);
}
