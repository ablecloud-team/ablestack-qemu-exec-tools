#!/usr/bin/env bash
set -eu
# Exercise the identity guard with a simulated KRBD mapping.
eval "$(sed -n '/^ftctl_xcolo_native_seed_uri()/,/^}/p' lib/ftctl/xcolo.sh | sed 's/-b "\$dev"/-n "\$dev"/;s/-r "\$sys\/pool_ns"/-n "\$sys"/')"
readlink(){ echo /dev/rbd12; }
cat(){
  case "${1##*/}" in
    pool) echo rbd;; name) echo test;; image_id) echo a1;;
    current_snap) echo -;; pool_ns) echo;; cluster_fsid) echo abc;;
    *) return 1;;
  esac
}
timeout(){ if [[ "$2" == ceph ]];then echo "$fs";else echo "$fixture";fi; }
fs=abc
fixture='{"id":"a1","size":4096,"features":["object-map","fast-diff"]}'
probe(){ ftctl_xcolo_native_seed_uri /dev/rbd/rbd/test 4096; }
[[ $(probe) == rbd:rbd/test ]]
fs=other
if probe; then exit 1;fi
fs=abc
if ftctl_xcolo_native_seed_uri /dev/rbd/rbd/test 1024;then exit 1;fi
fixture='{"id":"a2","size":4096}'
if probe;then exit 1;fi
fixture='{"id":"a1","size":4096,"parent":{"image":"base"}}'
rc=0;probe || rc=$?
[[ $rc == 2 ]]
