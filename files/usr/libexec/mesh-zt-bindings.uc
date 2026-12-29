// x86/64 Linux SOCK_DIAG_BY_FAMILY. Emit only the selected process's UDP
// listeners on its primary port. Discard incomplete or interrupted dumps.
import * as fs from 'fs';
import * as socket from 'socket';

if (length(ARGV) != 2 || !match(ARGV[0], /^[1-9][0-9]*$/) ||
    !match(ARGV[1], /^[1-9][0-9]*$/) || int(ARGV[1]) > 65535)
    exit(1);

let owned = {};
for (let fd in fs.glob('/proc/' + ARGV[0] + '/fd/*')) {
    let target = fs.readlink(fd);
    if (target)
        owned[target] = true;
}

function le32(data, offset) {
    return ord(data, offset) + 256 * ord(data, offset + 1) +
        65536 * ord(data, offset + 2) + 16777216 * ord(data, offset + 3);
}

// AF_NETLINK, NETLINK_SOCK_DIAG. Query IPv4/UDP in all socket states.
let netlink = socket.create(16, socket.SOCK_RAW | socket.SOCK_NONBLOCK, 4);
let header = [72,0,0,0, 20,0,1,3, 1,0,0,0, 0,0,0,0, 2,17,0,0, 255,255,255,255];
let request = '';
for (let i = 0; i < 72; i++)
    request += chr(header[i] ?? 0);
if (!netlink || netlink.send(request) != 72)
    exit(1);

let result = '';
for (let batch = 0; batch < 64; batch++) {
    let data = netlink.recv(65536);
    if (!length(data)) {
        sleep(10);
        continue;
    }
    for (let i = 0; i < length(data);) {
        if (i + 16 > length(data))
            exit(1);
        let size = le32(data, i);
        let kind = ord(data, i + 4) + 256 * ord(data, i + 5);
        if (size < 16 || i + size > length(data) || (ord(data, i + 6) & 16) || le32(data, i + 8) != 1)
            exit(1);
        if (kind == 3) {
            if (size >= 20 && le32(data, i + 16) != 0)
                exit(1);
            print(result);
            exit(0);
        }
        if (kind != 20 || size < 88 || ord(data, i + 16) != 2)
            exit(1);
        let port = ord(data, i + 20) * 256 + ord(data, i + 21);
        let inode = le32(data, i + 84);
        if (port == int(ARGV[1]) && owned['socket:[' + inode + ']']) {
            result += sprintf('%d %d.%d.%d.%d\n', le32(data, i + 56),
                ord(data, i + 24), ord(data, i + 25), ord(data, i + 26), ord(data, i + 27));
        }
        i += (size + 3) & ~3;
    }
}
exit(1);
