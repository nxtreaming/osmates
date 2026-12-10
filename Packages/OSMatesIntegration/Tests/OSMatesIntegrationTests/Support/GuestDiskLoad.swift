import Foundation
import OSMatesDomain

// What the forced stops and the disk format rows write in a guest: Python on Linux, Perl on macOS, whose base system
// has no Python. A flush is fsync on Linux and F_FULLFSYNC on macOS, where fsync leaves data in the drive's cache.
struct GuestDiskLoad {
    let system: GuestOperatingSystem

    var interpreter: String { system == .macOS ? "/usr/bin/perl" : "/usr/bin/python3" }
    var path: String { system == .macOS ? "/private/var/tmp/osmates-disk.pl" : "/var/tmp/osmates-disk.py" }
    var folder: String { system == .macOS ? "/private/var/tmp/osmates-cut" : "/var/tmp/osmates-cut" }
    var run: String { system == .macOS ? "/private/var/run/osmates-cut" : "/run/osmates-cut" }
    var measure: String { system == .macOS ? "/private/var/tmp/osmates-measure" : "/var/tmp/osmates-measure" }
    var script: String { system == .macOS ? Self.perl : Self.python }

    func command(_ arguments: String...) -> [String] {
        [interpreter, path] + arguments
    }

    func install(on machine: String, _ environment: IntegrationEnvironment) throws {
        try IntegrationEnvironment.run(
            environment.cli, ["vm", "exec", "-i", machine, "--", "/bin/sh", "-c", "cat > \(path)"], input: script)
    }

    // The last round flushed, and whether its file is whole.
    func acked(on machine: String, _ environment: IntegrationEnvironment) throws -> (round: Int, whole: Bool) {
        let fields = try environment.guestOutput(machine, command("check", folder)).split(separator: " ")
        return (fields.first.flatMap { Int($0) } ?? -1, fields.last == "whole")
    }

    // The last round `cut` flushed with its folder, written after that flush.
    func done(on machine: String, _ environment: IntegrationEnvironment) throws -> Int {
        Int(try environment.guestOutput(machine, "/bin/sh", "-c", "cat \(run)/done 2> /dev/null || echo 0")) ?? 0
    }

    static let python = #"""
        import hashlib, mmap, os, random, sys, time

        MIB = 1 << 20


        def aligned(size):
            buffer = mmap.mmap(-1, size)
            buffer.write(os.urandom(size))
            return buffer


        def put(folder, name, data):
            path = os.path.join(folder, name)
            with open(path + '.tmp', 'wb') as out:
                out.write(data)
                out.flush()
                os.fsync(out.fileno())
            os.rename(path + '.tmp', path)
            directory = os.open(folder, os.O_RDONLY)
            os.fsync(directory)
            os.close(directory)


        def acked(folder):
            try:
                with open(os.path.join(folder, 'acked'), 'rb') as source:
                    data = source.read()
            except FileNotFoundError:
                return 0, True
            head, _, payload = data.partition(b'\n')
            fields = head.split()
            if len(fields) != 2 or not fields[0].isdigit():
                return 0, False
            return int(fields[0]), hashlib.sha256(payload).hexdigest().encode() == fields[1]


        def cut(folder, run):
            os.makedirs(folder, exist_ok=True)
            os.makedirs(run, exist_ok=True)
            count = acked(folder)[0]
            block = os.urandom(64 << 10)
            data = os.open(os.path.join(folder, 'data.bin'), os.O_RDWR | os.O_CREAT, 0o644)
            os.ftruncate(data, 256 * MIB)
            stream = os.open(os.path.join(folder, 'stream.bin'), os.O_WRONLY | os.O_CREAT, 0o644)
            at = 0
            while True:
                for _ in range(16):
                    os.pwrite(data, block, random.randrange(4096) * len(block))
                os.fsync(data)
                os.pwrite(stream, block * 16, at)
                at = (at + 16 * len(block)) % (256 * MIB)
                count += 1
                payload = os.urandom(4096)
                put(folder, 'acked', b'%d %s\n' % (count, hashlib.sha256(payload).hexdigest().encode()) + payload)
                with open(os.path.join(folder, 'churn-%d' % (count % 64)), 'wb') as out:
                    out.write(payload)
                with open(os.path.join(run, 'done.tmp'), 'w') as out:
                    out.write('%d\n' % count)
                os.rename(os.path.join(run, 'done.tmp'), os.path.join(run, 'done'))


        def fill(folder, files, mib):
            os.makedirs(folder, exist_ok=True)
            chunk = os.urandom(4 * MIB)
            for index in range(files):
                with open(os.path.join(folder, 'fill-%d' % index), 'wb') as out:
                    for _ in range(mib // 4):
                        out.write(chunk)
                    out.flush()
                    os.fsync(out.fileno())
            os.sync()
            print(files * mib * MIB)


        def day(folder, first, rounds):
            os.makedirs(folder, exist_ok=True)
            chunk = os.urandom(4 * MIB)
            database = os.open(os.path.join(folder, 'db.bin'), os.O_RDWR | os.O_CREAT, 0o644)
            os.ftruncate(database, 64 * MIB)
            written = 0
            for turn in range(first, first + rounds):
                for name, chunks in [('big', 64)] + [('small-%d' % index, 1) for index in range(64)]:
                    with open(os.path.join(folder, '%d-%s' % (turn, name)), 'wb') as out:
                        for _ in range(chunks):
                            out.write(chunk)
                    written += chunks * 4 * MIB
                for _ in range(2048):
                    os.pwrite(database, chunk[:4096], random.randrange(16384) * 4096)
                    written += 4096
                os.fsync(database)
                os.sync()
                for name in os.listdir(folder):
                    number = name.split('-')[0]
                    if number.isdigit() and int(number) <= turn - 2:
                        os.remove(os.path.join(folder, name))
                os.sync()
            os.close(database)
            print(written)


        def sequential(path):
            buffer = aligned(MIB)
            output = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_DIRECT, 0o644)
            size = 2048 * MIB
            start = time.monotonic()
            for index in range(size // MIB):
                os.pwrite(output, buffer, index * MIB)
            os.fsync(output)
            took = time.monotonic() - start
            os.close(output)
            print('%.1f' % (size / took / 1e6))


        def random_writes(path):
            buffer = aligned(MIB)
            output = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_DIRECT, 0o644)
            size = 1024 * MIB
            for index in range(size // MIB):
                os.pwrite(output, buffer, index * MIB)
            os.fsync(output)
            block = memoryview(buffer)[:4096]
            count, start = 0, time.monotonic()
            while time.monotonic() - start < 30:
                os.pwrite(output, block, random.randrange(size // 4096) * 4096)
                count += 1
                if count % 256 == 0:
                    os.fsync(output)
            os.fsync(output)
            took = time.monotonic() - start
            os.close(output)
            print('%.0f' % (count / took))


        def sequential_reads(path):
            buffer = aligned(MIB)
            source = os.open(path, os.O_RDONLY | os.O_DIRECT)
            size = os.fstat(source).st_size
            start = time.monotonic()
            for index in range(size // MIB):
                os.preadv(source, [buffer], index * MIB)
            took = time.monotonic() - start
            os.close(source)
            print('%.1f' % (size / took / 1e6))


        def random_reads(path):
            buffer = aligned(MIB)
            block = memoryview(buffer)[:4096]
            source = os.open(path, os.O_RDONLY | os.O_DIRECT)
            blocks = os.fstat(source).st_size // 4096
            count, start = 0, time.monotonic()
            while time.monotonic() - start < 15:
                os.preadv(source, [block], random.randrange(blocks) * 4096)
                count += 1
            took = time.monotonic() - start
            os.close(source)
            print('%.0f' % (count / took))


        mode, arguments = sys.argv[1], sys.argv[2:]
        if mode == 'cut':
            cut(*arguments)
        elif mode == 'check':
            count, whole = acked(arguments[0])
            print(count, 'whole' if whole else 'torn')
        elif mode == 'fill':
            fill(arguments[0], int(arguments[1]), int(arguments[2]))
        elif mode == 'day':
            day(arguments[0], int(arguments[1]), int(arguments[2]))
        elif mode == 'sequential':
            sequential(arguments[0])
        elif mode == 'random':
            random_writes(arguments[0])
        elif mode == 'sequential-read':
            sequential_reads(arguments[0])
        elif mode == 'random-read':
            random_reads(arguments[0])
        else:
            sys.exit('unknown mode %s' % mode)
        """#

    static let perl = #"""
        use strict;
        use warnings;
        use Digest::SHA qw(sha256_hex);
        use Fcntl qw(O_RDONLY O_WRONLY O_RDWR O_CREAT O_TRUNC SEEK_SET);
        use File::Path qw(make_path);
        use Time::HiRes qw(time);

        use constant { MIB => 1 << 20, F_NOCACHE => 48, F_FULLFSYNC => 51 };

        sub random_bytes {
            my ($size) = @_;
            open(my $source, '<:raw', '/dev/urandom') or die "/dev/urandom: $!";
            (read($source, my $data, $size) // -1) == $size or die "/dev/urandom: short read";
            close($source);
            return $data;
        }

        sub open_file {
            my ($path, $flags, $uncached) = @_;
            sysopen(my $handle, $path, $flags, 0644) or die "$path: $!";
            fcntl($handle, F_NOCACHE, 1) or die "F_NOCACHE: $!" if $uncached;
            return $handle;
        }

        sub write_at {
            my ($handle, $data, $offset) = @_;
            sysseek($handle, $offset, SEEK_SET) or die "seek: $!";
            my $wrote = syswrite($handle, $data);
            die "write: $!" unless defined $wrote && $wrote == length($data);
        }

        sub read_at {
            my ($handle, $size, $offset) = @_;
            sysseek($handle, $offset, SEEK_SET) or die "seek: $!";
            my $read = sysread($handle, my $data, $size);
            die "read: $!" unless defined $read && $read == $size;
        }

        sub full_sync {
            my ($handle) = @_;
            fcntl($handle, F_FULLFSYNC, 0) or die "F_FULLFSYNC: $!";
        }

        sub put {
            my ($folder, $name, $data) = @_;
            my $handle = open_file("$folder/$name.tmp", O_WRONLY | O_CREAT | O_TRUNC);
            write_at($handle, $data, 0);
            full_sync($handle);
            close($handle);
            rename("$folder/$name.tmp", "$folder/$name") or die "rename: $!";
            my $directory = open_file($folder, O_RDONLY);
            full_sync($directory);
            close($directory);
        }

        sub acked {
            my ($folder) = @_;
            open(my $source, '<:raw', "$folder/acked") or return (0, 1);
            my $data = do { local $/; <$source> };
            close($source);
            my ($count, $digest, $payload) = $data =~ /\A(\d+) ([0-9a-f]{64})\n(.*)\z/s or return (0, 0);
            return ($count, sha256_hex($payload) eq $digest ? 1 : 0);
        }

        sub cut {
            my ($folder, $run) = @_;
            make_path($folder, $run);
            my ($count) = acked($folder);
            my $block = random_bytes(64 << 10);
            my $data = open_file("$folder/data.bin", O_RDWR | O_CREAT);
            truncate($data, 256 * MIB) or die "truncate: $!";
            my $stream = open_file("$folder/stream.bin", O_WRONLY | O_CREAT);
            my $at = 0;
            while (1) {
                write_at($data, $block, int(rand(4096)) * length($block)) for 1 .. 16;
                full_sync($data);
                write_at($stream, $block x 16, $at);
                $at = ($at + 16 * length($block)) % (256 * MIB);
                $count++;
                my $payload = random_bytes(4096);
                put($folder, 'acked', "$count " . sha256_hex($payload) . "\n" . $payload);
                my $churn = open_file("$folder/churn-" . ($count % 64), O_WRONLY | O_CREAT | O_TRUNC);
                write_at($churn, $payload, 0);
                close($churn);
                my $done = open_file("$run/done.tmp", O_WRONLY | O_CREAT | O_TRUNC);
                write_at($done, "$count\n", 0);
                close($done);
                rename("$run/done.tmp", "$run/done") or die "rename: $!";
            }
        }

        sub fill {
            my ($folder, $files, $mib) = @_;
            make_path($folder);
            my $chunk = random_bytes(4 * MIB);
            for my $index (0 .. $files - 1) {
                my $handle = open_file("$folder/fill-$index", O_WRONLY | O_CREAT | O_TRUNC);
                write_at($handle, $chunk, $_ * 4 * MIB) for 0 .. $mib / 4 - 1;
                full_sync($handle);
                close($handle);
            }
            system('/bin/sync') == 0 or die "sync: $?";
            print $files * $mib * MIB, "\n";
        }

        sub day {
            my ($folder, $first, $rounds) = @_;
            make_path($folder);
            my $chunk = random_bytes(4 * MIB);
            my $database = open_file("$folder/db.bin", O_RDWR | O_CREAT);
            truncate($database, 64 * MIB) or die "truncate: $!";
            my $written = 0;
            for my $turn ($first .. $first + $rounds - 1) {
                for my $file (['big', 64], map { ["small-$_", 1] } 0 .. 63) {
                    my ($name, $chunks) = @$file;
                    my $handle = open_file("$folder/$turn-$name", O_WRONLY | O_CREAT | O_TRUNC);
                    write_at($handle, $chunk, $_ * 4 * MIB) for 0 .. $chunks - 1;
                    close($handle);
                    $written += $chunks * 4 * MIB;
                }
                for (1 .. 2048) {
                    write_at($database, substr($chunk, 0, 4096), int(rand(16384)) * 4096);
                    $written += 4096;
                }
                full_sync($database);
                system('/bin/sync') == 0 or die "sync: $?";
                opendir(my $listing, $folder) or die "$folder: $!";
                for my $name (readdir($listing)) {
                    unlink("$folder/$name") if $name =~ /\A(\d+)-/ && $1 <= $turn - 2;
                }
                closedir($listing);
                system('/bin/sync') == 0 or die "sync: $?";
            }
            close($database);
            print "$written\n";
        }

        sub sequential {
            my ($path) = @_;
            my $buffer = random_bytes(MIB);
            my $handle = open_file($path, O_WRONLY | O_CREAT | O_TRUNC, 1);
            my $size = 2048 * MIB;
            my $start = time;
            write_at($handle, $buffer, $_ * MIB) for 0 .. $size / MIB - 1;
            full_sync($handle);
            my $took = time - $start;
            close($handle);
            printf "%.1f\n", $size / $took / 1e6;
        }

        sub random_writes {
            my ($path) = @_;
            my $buffer = random_bytes(MIB);
            my $handle = open_file($path, O_RDWR | O_CREAT | O_TRUNC, 1);
            my $size = 1024 * MIB;
            write_at($handle, $buffer, $_ * MIB) for 0 .. $size / MIB - 1;
            full_sync($handle);
            my $block = substr($buffer, 0, 4096);
            my ($count, $start) = (0, time);
            while (time - $start < 30) {
                write_at($handle, $block, int(rand($size / 4096)) * 4096);
                full_sync($handle) if ++$count % 256 == 0;
            }
            full_sync($handle);
            printf "%.0f\n", $count / (time - $start);
            close($handle);
        }

        sub sequential_reads {
            my ($path) = @_;
            my $handle = open_file($path, O_RDONLY, 1);
            my $size = -s $path;
            my $start = time;
            read_at($handle, MIB, $_ * MIB) for 0 .. $size / MIB - 1;
            my $took = time - $start;
            close($handle);
            printf "%.1f\n", $size / $took / 1e6;
        }

        sub random_reads {
            my ($path) = @_;
            my $handle = open_file($path, O_RDONLY, 1);
            my $blocks = int((-s $path) / 4096);
            my ($count, $start) = (0, time);
            while (time - $start < 15) {
                read_at($handle, 4096, int(rand($blocks)) * 4096);
                $count++;
            }
            printf "%.0f\n", $count / (time - $start);
            close($handle);
        }

        my $mode = shift(@ARGV) // '';
        if ($mode eq 'cut') { cut(@ARGV) }
        elsif ($mode eq 'check') { my ($count, $whole) = acked($ARGV[0]); print "$count ", ($whole ? 'whole' : 'torn'), "\n" }
        elsif ($mode eq 'fill') { fill(@ARGV) }
        elsif ($mode eq 'day') { day(@ARGV) }
        elsif ($mode eq 'sequential') { sequential(@ARGV) }
        elsif ($mode eq 'random') { random_writes(@ARGV) }
        elsif ($mode eq 'sequential-read') { sequential_reads(@ARGV) }
        elsif ($mode eq 'random-read') { random_reads(@ARGV) }
        else { die "unknown mode $mode\n" }
        """#
}
