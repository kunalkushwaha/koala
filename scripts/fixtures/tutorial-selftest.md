D19A: the runner's self-test. Two commands must fail (marked); every other one must pass.

```console
$ echo hello
hello
$ cd /tmp && pwd
/tmp
$ printf 'no newline'
no newline
$ echo 'id 3f9a1c2e-1111-4a4a-8b8b-0123456789ab at 2026-11-06 10:30:48'
id 9d9d9d9d-2222-4b4b-9c9c-ba9876543210 at 2026-01-01 00:00:00
$ printf 'a\nb\nc\nd\n'
a
…
d
$ echo "size 614 MiB"
size … MiB
$ printf 'copying 1\rcopying 2\r\033[Kdone\n'
done
$ [ -t 1 ] && echo 'a terminal'
a terminal
$ echo wrong   # must FAIL: output differs
right
```

<!-- tutorial: fails -->
```console
$ sh -c 'echo nope >&2; exit 2'
nope
```

<!-- tutorial: stdin secret-value -->
```console
$ read v; echo "got ${#v} chars"
got 12 chars
```

<!-- tutorial: file hello.json -->
```json
{"hello": "world"}
```

```console
$ cat hello.json && rm hello.json
{"hello": "world"}
```

<!-- tutorial: answer y n -->
```console
$ printf 'One? [y/N] '; read a; printf 'Two? [y/N] '; read b; echo "got $a $b"
One? [y/N] y
Two? [y/N] n
got y n
```

<!-- tutorial: skip -->
```console
$ brew install something
```
<!-- tutorial-run: true -->

```console
$ false   # must FAIL: exit 1
```
