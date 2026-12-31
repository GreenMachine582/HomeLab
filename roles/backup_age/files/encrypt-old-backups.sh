#!/bin/bash
# Encrypts the readable backups in the given directories, then deletes the
# originals. Used by playbooks/backup_encrypt_old.yml.
#
#   encrypt-old-backups.sh <age> <recipients file> <directory>...
#
# Each file keeps its owner, mode and date, so pruning still sees its real
# age. An original goes only once its encrypted copy is complete and on disk.
# Safe to stop and run again.
set -euo pipefail
shopt -s nullglob
umask 077

age="$1" recipients="$2"
shift 2

for dir in "$@"; do
    [[ -d $dir ]] || { echo "No directory $dir" >&2; exit 1; }
    count=0
    for f in "$dir"/etcd-*.db "$dir"/pki-*.tar.gz "$dir"/pg_dumpall-*.sql.gz; do
        if [[ ! -e $f.age ]]; then
            "$age" -R "$recipients" < "$f" > "$f.age.part"
            chown --reference="$f" "$f.age.part"
            chmod --reference="$f" "$f.age.part"
            touch --reference="$f" "$f.age.part"
            sync "$f.age.part"
            mv "$f.age.part" "$f.age"
            sync "$dir"
        fi
        rm -f -- "$f"
        count=$((count + 1))
    done
    echo "$dir: encrypted $count"
done
