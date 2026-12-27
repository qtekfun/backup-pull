#!/bin/bash
# Tests of the image against a simulated server. They need only docker.
#   docker build -t backup-pull:test . && tests/run.sh
# shellcheck disable=SC2016,SC2028 # what is between single quotes runs in the containers
W=$(cd "$(dirname "$0")" && pwd)
IMAGE=${IMAGE:-backup-pull:test}
FAILED=0
export MIRRORS='
# a comment
cloud||/appdata_*/ *.log index.html
small||/appdata_*/ *.log index.html
immich/library|Immich_Files/library|
immich/upload|Immich_Files/upload|
immich/profile|Immich_Files/profile|'
docker build -q -t pulltest-srv "$W/server" >/dev/null || exit 1
C(){ docker run --rm --network pullnet --read-only --tmpfs /tmp --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --security-opt no-new-privileges -e SOURCE_HOST=pull-src -e SOURCE_HOST_KEY="$HK" -e MIN_LIMIT=5 -e MIRRORS -e SOURCE_USER=nasbackup -v pull-b:/backup -v pull-s:/state -v pull-old:/seed:ro "$IMAGE" "$@" 2>&1; }
S(){ docker exec pull-src sh -c "$1"; }
B(){ docker run --rm -v pull-b:/backup -v pull-s:/state --entrypoint sh "$IMAGE" -c "$1"; }
T(){ if grep -qE "$2" <<<"$OUT"; then echo "PASS $1"; else echo "FAIL $1"; FAILED=1; echo "$OUT" | tail -12; fi; }
docker rm -f pull-src >/dev/null 2>&1; docker volume rm pull-b pull-s pull-old >/dev/null 2>&1; docker network create pullnet >/dev/null 2>&1
docker run -d --name pull-src --network pullnet pulltest-srv >/dev/null
HK=$(docker exec pull-src cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
PUB=$(C key | tail -1)
S "mkdir -p /export/dumps/current/authelia /export/cloud/u/files /export/cloud/appdata_x /export/small/a /export/immich/library /export/immich/upload /export/immich/profile
 cd /export; echo sql > dumps/current/a.sql; echo s > dumps/current/authelia/db; for i in \$(seq 200); do echo v\$i > cloud/u/files/f\$i; echo p\$i > immich/library/p\$i.jpg; done
 echo e > 'cloud/u/files/👨‍🍳 ñandú ???.md'; echo c > cloud/appdata_x/c; echo l > cloud/app.log; ln -s /etc/passwd cloud/u/files/link; echo n > small/a/n; echo u > immich/upload/u; echo r > immich/profile/r; chown -R 33:33 cloud
 cat > /mk <<'X'
cd /export/dumps/current; find . -type f ! -name SHA256SUMS ! -name CREATED -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS; date +%s > CREATED
X
 sh /mk; echo 'restrict,command=\"/usr/bin/rrsync -ro /export\" $PUB' > /srv/nasbackup/.ssh/authorized_keys"
# old copy, as seed: 199 equal, 1 different
docker exec pull-src tar -C /export/immich -cf - library | docker run --rm -i -v pull-old:/seed --entrypoint sh "$IMAGE" -c 'mkdir -p /seed/Immich_Files && tar -C /seed/Immich_Files -xf - && for i in 1 2 3 4 5 6 7 8 9; do echo OLD-DIFFERENT > /seed/Immich_Files/library/p$i.jpg; done'
OUT=$(C check); T "check reads all" "immich/profile: readable"; [[ $(grep -c readable <<<"$OUT") = 6 ]] && echo "PASS six folders" || { echo "FAIL six folders"; FAILED=1; }
OUT=$(C now); T "first run" "\] OK"; echo "$OUT" | grep -E "new,"
OUT=$(B 'cd /backup/files; cat immich/library/p7.jpg; ls cloud; ls cloud/u/files | grep ñ; stat -c %u cloud/u/files/f1; readlink cloud/u/files/link; ls /backup/dumps'); T "seed did not win" "^p7$"; T "emoji" "ñandú"; T "owner kept" "^33$"; grep -qE "appdata|\.log" <<<"$OUT" && { echo "FAIL excludes"; FAILED=1; } || echo "PASS excludes"
OUT=$(C now); T "second run without changes" "201 files here; 0 new, 0 changed, 0 deleted"
S 'cd /export/immich/library; rm p1.jpg p2.jpg; echo changed-x > p3.jpg; echo new > new.jpg'
OUT=$(C now); T "small change" "1 new, 1 changed, 2 deleted"; T "small change OK" "\] OK"
S 'cd /export/immich/library; for f in *; do echo encrypted-$f > $f; done'
OUT=$(C now); T "ransomware stops" "NOT copied, it would delete 0 and change 199"; T "others go on" "small: copying"; OUT=$(B 'cat /backup/files/immich/library/p10.jpg'); T "good copy kept" "^p10$"
OUT=$(C force immich/library); T "force" "\] OK"
S 'rm -rf /export/cloud/u'
OUT=$(C now); T "mass deletion stops" "NOT copied, it would delete 20"
S 'rm /export/small/a/n'; OUT=$(C now); T "small folder emptied stops" "small: NOT copied, the origin is empty"
S 'mkdir -p /export/cloud/u/files; echo tampered >> /export/dumps/current/a.sql'; OUT=$(C now); T "bad checksum" "checksums do not match"
S 'sh /mk; echo x > /export/dumps/current/extra'; OUT=$(C now); T "extra file" "4 files, 2 in the list|3 files, 2 in the list"
S 'rm /export/dumps/current/extra; sh /mk; echo $(( $(date +%s) - 200000 )) > /export/dumps/current/CREATED'; OUT=$(C now); T "old dumps" "55 hours old"
OUT=$(HK="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJmRG1kVnYhYB0mGmYHQwm7dQJr0h5Y0cXl5a5yq9gkE" C check); T "other server refused" "Host key verification failed"
OUT=$(MIRRORS='../etc||' C key); T "name that leaves the folder refused" "not a valid folder"
docker stop -t1 pull-src >/dev/null; OUT=$(C now); T "origin down" "WITH PROBLEMS"
OUT=$(B 'ls -a /backup/files/immich/library | wc -l; ls -A /backup/dumps'); echo "$OUT" | tr '\n' ' '
docker rm -f pull-src >/dev/null; docker volume rm pull-b pull-s pull-old >/dev/null; docker network rm pullnet >/dev/null; echo
exit $FAILED
