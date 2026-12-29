#!/bin/bash
# 任务并行的回归测试：在一个新建的临时目录里建一个小仓库，用假的 codex 顶替模型，把
# aiw ready / worktree / merge / test --merged 的各条路走一遍。不碰真实的需求和缓存。
# 用法：bash tests/task-parallel.sh    全部通过时退出码是 0。
# 临时目录不自动删，路径打印在最后，留着可以看现场。只在 macOS 上跑过（用了 sed -i ''）。
REPO=$(cd "$(dirname "$0")/.." && pwd)
AIW=$REPO/bin/aiw
S=$(cd "$(mktemp -d)" && pwd -P) || exit 1
mkdir -p $S/bin $S/work $S/cache/src; cd $S
sed -e "s#work_root = .*#work_root = \"$S/work\"#" -e "s#cache_root = .*#cache_root = \"$S/cache\"#" "$REPO/models.toml" > models.toml
export AIW_MODELS=$S/models.toml PATH=$S/bin:$PATH
printf '#!/bin/sh\nsleep "${FAKE_SLEEP:-0}"; echo fake; for a; do last=$a; done\n' > bin/codex; chmod +x bin/codex
git init -q -b main src; cd src; git config user.name t; git config user.email t@t
printf 'a1\na2\na3\n' > a.txt; echo b1 > b.txt; echo c1 > c.txt; printf '\000\001bin0' > img.bin; echo d1 > del1.txt; echo d2 > del2.txt
echo '*.gen' > .gitignore
printf '#!/bin/sh\ntest ! -f FAIL && ! grep -l "^<<<<<<<" *.txt >/dev/null\n' > check.sh
git add -A; git commit -qm init; cd ..
printf 'base = "main"\ntest = ["sh check.sh"]\n' > cache/src/project.toml
$AIW start src w1 --offline >/dev/null || exit 1
W=src/w1; C=$S/work/src/w1; WT=$C.worktrees; ST=$S/cache/src/w1/state.json
pass=0; fail=0
ok() { if eval "$2" >/dev/null 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
has() { grep -q -- "$2" <<<"$1"; }
field() { python3 -c "import json,sys;d=json.load(open('$ST'));t=[x for x in d['tasks'] if x['id']=='$1'][0];print(t.get('$2'))"; }
t() { $AIW task $W "$@" >/dev/null; }
commit() { git -C "$1" add -A; git -C "$1" commit -qm "$2"; }

# ---- 就绪判断 ----
t T1 --files a.txt; t T2 --files b.txt; t T3 --after T1,T2 --files a.txt c.txt; t T4 --files A.txt; t T5
r=$($AIW ready $W)
ok "ready T1 T2" 'has "$r" "\"T1\"" && [ "$(python3 -c "import json,sys;print(json.loads(sys.argv[1])[\"ready\"])" "$r")" = "['"'T1'"', '"'T2'"']" ]'
ok "T4 overlap" 'has "$r" "T4\": \"和 T1 预计改的文件重叠"'
ok "T5 solo" 'has "$r" "T5 没登记预计改的文件，要单独做"'
ok "wildcard rejected" '! $AIW task $W TX --files "*.py"'
ok "brackets accepted" '$AIW task $W TX --files "app/[id]/page.tsx" && $AIW task $W TX --step 完成 --status 完成'
ok "no worktree yet" '! $AIW test $W --task T1'
t T4 --step 完成 --status 完成; t T5 --step 完成 --status 完成   # 验完了，让开

# ---- 直接前进；接上去要先测 ----
$AIW worktree $W --task T1 >/dev/null; $AIW worktree $W --task T2 >/dev/null
ok "two worktrees" '[ -d $WT/1 ] && [ -d $WT/2 ]'
ok "T4 refused" '! $AIW worktree $W --task T4'
echo a0 >> $WT/1/a.txt
ok "merge refuses dirty" '! $AIW merge $W --task T1'
ok "cannot mark done while holding" '! $AIW task $W T1 --status 完成'
commit $WT/1 "T1"; echo b2 >> $WT/2/b.txt; commit $WT/2 "T2"
r=$($AIW merge $W --task T1); ok "T1 merged" 'has "$r" "\"merged\""'
r=$($AIW merge $W --task T2); ok "T2 rebased" 'has "$r" "\"rebased\""'
r=$($AIW merge $W --task T2); ok "T2 needs test" 'has "$r" "needs_test"'
r=$($AIW test $W --task T2 --merged 2>/dev/null); ok "merged test recorded" 'has "$r" merge_tested'
r=$($AIW merge $W --task T2); ok "T2 merged" 'has "$r" "\"merged\""'
ok "linear history" '[ "$(git -C $C log --format=%s | tr "\n" " ")" = "T2 T1 init " ] && [ -z "$(git -C $C log --merges --format=%h)" ]'
ok "task branches gone" '[ "$(git -C $C branch --format="%(refname:short)" | tr "\n" " ")" = "aiw/w1 main " ]'

# ---- 做完的任务：只读运行不改状态，不能再派写代码的活 ----
$AIW run $W --role review --task T1 --no-tab --prompt x >/dev/null 2>&1
ok "done task stays done after review" '[ "$(field T1 status)" = "完成" ]'
ok "write run refused on done task" '! $AIW run $W --role code-simple --task T1 --no-tab --prompt x'

# ---- 手动 rebase 过的不能不测就合回 ----
t T6 --files d.txt
$AIW worktree $W --task T3 >/dev/null; $AIW worktree $W --task T6 >/dev/null
W3=$(field T3 worktree); W6=$(field T6 worktree)
echo c2 >> $W3/c.txt; commit $W3 "T3"; echo d > $W6/d.txt; commit $W6 "T6"
$AIW merge $W --task T3 >/dev/null
git -C $W6 rebase -q aiw/w1
r=$($AIW merge $W --task T6); ok "manual rebase needs test" 'has "$r" needs_test'
# 测试留下文件：未跟踪的和改了跟踪的
printf '#!/bin/sh\necho junk > leftover.tmp; echo x >> c.txt; test ! -f FAIL\n' > $W6/check.sh; git -C $W6 commit -qam "T6 check" 
r=$($AIW test $W --task T6 --merged 2>/dev/null); ok "leftovers cleaned" 'has "$r" cleaned && has "$r" merge_tested && [ -z "$(git -C $W6 status --porcelain)" ]'
r=$($AIW merge $W --task T6); ok "T6 merged" 'has "$r" "\"merged\""'
git -C $C show HEAD:check.sh >/dev/null; (cd $C && git revert -q --no-edit HEAD~0 2>/dev/null; true)
# 把 check.sh 恢复成原样，直接在需求分支上提交（相当于人改了文档那一类提交）
printf '#!/bin/sh\ntest ! -f FAIL && ! grep -l "^<<<<<<<" *.txt >/dev/null\n' > $C/check.sh; git -C $C commit -qam "restore check" 2>/dev/null; git -C $C status --short | grep -q . && git -C $C checkout -q -- .

# ---- 冲突：文本、二进制、一删一改、被忽略的文件 ----
t T8 --files img.bin del1.txt del2.txt; t T9 --files x.gen
$AIW worktree $W --task T8 >/dev/null; $AIW worktree $W --task T9 >/dev/null
W8=$(field T8 worktree); W9=$(field T9 worktree)
sed -i '' 's/^a1$/a1-T8/' $W8/a.txt; printf '\000\001bin8' > $W8/img.bin; echo d1x >> $W8/del1.txt; git -C $W8 rm -q del2.txt; commit $W8 "T8"
sed -i '' 's/^a1$/a1-T9/' $W9/a.txt; printf '\000\001bin9' > $W9/img.bin; git -C $W9 rm -q del1.txt; echo d2x >> $W9/del2.txt; echo gen > $W9/x.gen; git -C $W9 add -f x.gen; echo n > "$W9/中文 文件.txt"; commit $W9 "T9 line one

body"
$AIW merge $W --task T8 >/dev/null
r=$($AIW merge $W --task T9); 
ok "conflict reported" 'has "$r" "\"conflict\""'
ok "text conflict has markers" 'has "$r" "冲突标记在文件里" && grep -q "^<<<<<<<" $W9/a.txt'
ok "binary conflict explained" 'has "$r" "放不了冲突标记"'
ok "delete/modify explained" 'has "$r" "任务删掉了它" && has "$r" "任务改了它"'
ok "ignored file kept visible" 'has "$r" ignored_but_kept && git -C $W9 status --porcelain | grep -q "x.gen"'
ok "new file with spaces present" '[ -f "$W9/中文 文件.txt" ]'
ok "message saved" 'grep -q "T9 line one" $S/cache/src/w1/tasks/T9/commit-message.txt'
ok "backup ref" '[ -n "$(git -C $C for-each-ref refs/aiw)" ]'
ok "status shows conflict" '[ "$(field T9 status)" = "冲突" ]'
tip=$(git -C $C for-each-ref --format="%(objectname)" refs/aiw | head -1)
printf 'a1-T8-T9\na2\na3\na0\n' > $W9/a.txt; git -C $W9 show $tip:img.bin > $W9/img.bin; git -C $W9 rm -q --cached del1.txt 2>/dev/null; rm -f $W9/del1.txt
r=$($AIW test $W --task T9 2>/dev/null); ok "test passes after resolve" 'has "$r" "\"passed\": true"'
git -C $W9 add -A; git -C $W9 commit -qF $S/cache/src/w1/tasks/T9/commit-message.txt
r=$($AIW merge $W --task T9); ok "T9 merged after resolve" 'has "$r" "\"merged\""'
ok "ignored file landed" 'git -C $C show HEAD:x.gen'
ok "binary landed" '[ "$(git -C $C show HEAD:img.bin | tail -c 4)" = "bin9" ]'

# ---- 几次提交合成一次就没有冲突 ----
t T10 --files f.txt; t T11 --files g.txt
$AIW worktree $W --task T10 >/dev/null; $AIW worktree $W --task T11 >/dev/null
W10=$(field T10 worktree); W11=$(field T11 worktree)
sed -i '' 's/^a2$/a2-T10/' $W10/a.txt; commit $W10 "T10"
sed -i '' 's/^a2$/a2-T11/' $W11/a.txt; commit $W11 "T11 first"; sed -i '' 's/^a2-T11$/a2/' $W11/a.txt; echo g > $W11/g.txt; commit $W11 "T11 second"
$AIW merge $W --task T10 >/dev/null
r=$($AIW merge $W --task T11); ok "squash clean -> rebased" 'has "$r" "\"rebased\"" && [ "$(git -C $W11 rev-list --count aiw/w1..HEAD)" = 1 ]'
$AIW test $W --task T11 --merged >/dev/null 2>&1; r=$($AIW merge $W --task T11); ok "T11 merged" 'has "$r" "\"merged\""'

# ---- 没有要合回的；让出；合回被打断 ----
t T12 --files h.txt; t T13 --files i.txt; t T14 --files j.txt
$AIW worktree $W --task T12 >/dev/null; $AIW worktree $W --task T13 >/dev/null; $AIW worktree $W --task T14 >/dev/null
W12=$(field T12 worktree); W13=$(field T13 worktree); W14=$(field T14 worktree)
ok "empty needs flag" '! $AIW merge $W --task T12'
r=$($AIW merge $W --task T12 --empty); ok "empty merged" 'has "$r" "\"merged\"" && [ "$(field T12 status)" = "完成" ]'
echo i > $W13/i.txt
ok "release refuses dirty" '! $AIW worktree $W --task T13 --release'
rm $W13/i.txt
r=$($AIW worktree $W --task T13 --release); ok "release ok" 'has "$r" released && [ "$(field T13 worktree)" = "None" ]'
ok "released task ready again" 'has "$($AIW ready $W)" "\"T13\""'
echo j > $W14/j.txt; commit $W14 "T14"; tip14=$(git -C $W14 rev-parse HEAD)
# 模拟：需求分支已经前进，记账之前被打断
python3 - <<PY
import json
d=json.load(open('$ST'))
[x for x in d['tasks'] if x['id']=='T14'][0]['merging']='$tip14'
json.dump(d,open('$ST','w'),ensure_ascii=False)
PY
git -C $C merge -q --ff-only $tip14
r=$($AIW merge $W --task T14); ok "interrupted merge finishes" 'has "$r" "\"merged\"" && [ "$(field T14 status)" = "完成" ]'

# ---- 钩子失败、目录被删、没启动成的运行 ----
printf '#!/bin/sh\nexit 1\n' > $C/.git/hooks/post-checkout; chmod +x $C/.git/hooks/post-checkout
t T15 --files k.txt; t T16 --files l.txt
r=$($AIW worktree $W --task T15 2>&1); ok "worktree despite failing hook" 'has "$r" "\"worktree\""'
W15=$(field T15 worktree); echo k > $W15/k.txt; commit $W15 "T15"
rm -rf "${W15:?}"
r=$($AIW worktree $W --task T15 2>&1); ok "deleted dir recreated with commit" 'has "$r" "\"created\": true" && [ -f $W15/k.txt ]'
r=$($AIW merge $W --task T15 2>&1); ok "merge despite failing hook" 'has "$r" "\"merged\""'
rm $C/.git/hooks/post-checkout
$AIW worktree $W --task T16 >/dev/null; W16=$(field T16 worktree); echo l > $W16/l.txt; commit $W16 "T16"
python3 - <<PY
import json
d=json.load(open('$ST'))
d['runs'].append({"n":len(d['runs'])+1,"task":"T16","role":"code-simple","label":"x","access":"write","tool":"codex","model":"m","effort":None,"round":1,"result":"starting","started":None,"ended":None,"exit":None,"log":"/dev/null","out":None,"window_id":None,"block_id":None,"pid":None,"cwd":"$W16","launcher_pid":999999})
json.dump(d,open('$ST','w'),ensure_ascii=False)
PY
r=$($AIW merge $W --task T16 2>&1); ok "stale starting run closed, merged" 'has "$r" "\"merged\""'

# ---- 顺序、等人、上限、同目录写入 ----
t U1 --files p; t U2 --files p q; t U3 --files q; t U4 --files r
t T13 --step 完成 --status 完成
r=$($AIW ready $W); ok "plan order: U3 waits for U2" 'has "$r" "U3\": \"和排在前面的 U2" && has "$r" "\"U4\""'
t U4 --waiting "额度"; r=$($AIW ready $W); ok "waiting task not ready" 'has "$r" "U4\": \"这个任务在等人"'
ok "board shows task waiting" '$AIW status $W | head -1 | grep -q "等你：U4 额度"'
t U4 --no-waiting
$AIW set $W --waiting "改拆分" >/dev/null; ok "requirement waiting blocks all" '[ "$($AIW ready $W | python3 -c "import json,sys;print(json.load(sys.stdin)[\"ready\"])")" = "[]" ]'; $AIW set $W --no-waiting >/dev/null
$AIW worktree $W --task U1 >/dev/null; $AIW worktree $W --task U4 >/dev/null
FAKE_SLEEP=3 $AIW run $W --role code-simple --task U1 --no-tab --prompt x >/dev/null 2>&1 &
sleep 1
ok "other worktree may run" 'FAKE_SLEEP=0 $AIW run $W --role code-simple --task U4 --no-tab --prompt x'
ok "same worktree refused" '! $AIW run $W --role code-simple --task U1 --no-tab --prompt y'
ok "merge waits for run" '! $AIW merge $W --task U1'
wait
# ---- 冲突全是没有标记的那种：不能被当成“没有要合回的” ----
$AIW merge $W --task U1 --empty >/dev/null; $AIW merge $W --task U4 --empty >/dev/null
t U2 --step 完成 --status 完成; t U3 --step 完成 --status 完成
t V1 --files v1; t V2 --files v2
$AIW worktree $W --task V1 >/dev/null; $AIW worktree $W --task V2 >/dev/null
X1=$(field V1 worktree); X2=$(field V2 worktree)
printf '\000\001v1' > $X1/img.bin; commit $X1 "V1"; printf '\000\001v2' > $X2/img.bin; commit $X2 "V2"
$AIW merge $W --task V1 >/dev/null
r=$($AIW merge $W --task V2); ok "binary-only conflict reported" 'has "$r" "\"conflict\"" && [ -z "$(git -C $X2 status --porcelain)" ]'
r=$($AIW merge $W --task V2 2>&1); ok "merge refuses unresolved conflict" 'has "$r" "还没有解决后的提交" && has "$r" "img.bin"'
ok "empty refuses unresolved conflict" '! $AIW merge $W --task V2 --empty'
ok "release refuses unresolved conflict" '! $AIW worktree $W --task V2 --release'
ok "task still open" '[ "$(field V2 status)" = "冲突" ]'
git -C $X2 show $(git -C $C for-each-ref --format="%(objectname)" refs/aiw | tail -1):img.bin > $X2/img.bin 2>/dev/null; printf '\000\001v2' > $X2/img.bin; commit $X2 "V2 again"
r=$($AIW merge $W --task V2); ok "merged after resolving" 'has "$r" "\"merged\"" && [ "$(git -C $C show HEAD:img.bin | tail -c 2)" = "v2" ]'
# ---- 第二遍复查补的检查 ----
addrun() { python3 - "$@" <<PY
import json,sys
d=json.load(open('$ST'))
run={"n":len(d['runs'])+1,"task":None,"role":"code-simple","label":"x","access":"write","tool":"codex","model":"m","effort":None,"round":1,"result":"starting","started":None,"ended":None,"exit":None,"log":"/dev/null","out":None,"window_id":None,"block_id":None,"pid":None}
for kv in sys.argv[1:]:
    k,v=kv.split("=",1); run[k]=int(v) if v.isdigit() else v
d['runs'].append(run); json.dump(d,open('$ST','w'),ensure_ascii=False); print(run["n"])
PY
}
setfield() { python3 - <<PY
import json
d=json.load(open('$ST'))
[x for x in d['tasks'] if x['id']=='$1'][0]['$2']=$3
json.dump(d,open('$ST','w'),ensure_ascii=False)
PY
}
# N6：合回后的任务在 clone 里做过只读运行，改回没做完也不算旧做法
t T1 --step 写 --status 待做
r=$($AIW ready $W); ok "N6 read-only run is not legacy" '[ "$(python3 -c "import json,sys;print(json.loads(sys.argv[1])[\"in_clone\"])" "$r")" = "[]" ]'
t T1 --step 完成 --status 完成
# N5：worktree 建到一半
t N5 --files n5.txt
$AIW worktree $W --task N5 >/dev/null; WN5=$(field N5 worktree)
setfield N5 base None; rm $WN5/a.txt
ok "N5 half-made worktree refuses work" '! $AIW test $W --task N5'
r=$($AIW worktree $W --task N5 2>&1); ok "N5 retry completes checkout" '[ -f $WN5/a.txt ] && [ "$(field N5 base)" != "None" ]'
ok "N5 work allowed afterwards" '$AIW test $W --task N5'
# N9：不在任务分支上时也要查
git -C $WN5 switch -q --detach; echo junk > $WN5/junk.txt
ok "N9 release refuses dirty detached" '! $AIW worktree $W --task N5 --release'
git -C $WN5 add -A; git -C $WN5 commit -qm stray
ok "N9 release refuses stray commit" '! $AIW worktree $W --task N5 --release'
git -C $WN5 switch -q --detach aiw/w1
r=$($AIW worktree $W --task N5 --release 2>&1); ok "N9 release ok when nothing to lose" 'has "$r" released'
t N5 --step 完成 --status 完成
# N4：合回被打断后任务又动过
t N4 --files n4.txt; $AIW worktree $W --task N4 >/dev/null; WN4=$(field N4 worktree)
echo 1 > $WN4/n4.txt; commit $WN4 "N4 a"; tipN4=$(git -C $WN4 rev-parse HEAD)
setfield N4 merging "'$tipN4'"; git -C $C merge -q --ff-only $tipN4
echo 2 >> $WN4/n4.txt; commit $WN4 "N4 b"
r=$($AIW merge $W --task N4); ok "N4 moved-on task not auto-finished" 'has "$r" needs_test && [ "$(field N4 merging)" = "None" ] && [ "$(field N4 status)" != "完成" ]'
# N3：测试期间又派过活
printf 'base = "main"\ntest = ["sleep 3", "sh check.sh"]\n' > $S/cache/src/project.toml
$AIW test $W --task N4 --merged > $S/n3.out 2>/dev/null &
sleep 1; $AIW run $W --role review --task N4 --no-tab --prompt x >/dev/null 2>&1; wait
ok "N3 run during merged test voids it" 'grep -q "又派过活" $S/n3.out && ! grep -q merge_tested $S/n3.out'
# N8：清不掉的要报出来
printf 'base = "main"\ntest = ["git init -q nested", "sh check.sh"]\n' > $S/cache/src/project.toml
r=$($AIW test $W --task N4 --merged 2>/dev/null); ok "N8 uncleanable leftovers reported" 'has "$r" not_cleaned && has "$r" nested'
printf 'base = "main"\ntest = ["sh check.sh"]\n' > $S/cache/src/project.toml
ok "N8 merge refuses leftovers" '! $AIW merge $W --task N4'
rm -rf "${WN4:?}/nested"
r=$($AIW merge $W --task N4); ok "N4 merged" 'has "$r" "\"merged\""'
# N7：改名成被忽略的路径
t N7a --files n7a; t N7b --files n7b
$AIW worktree $W --task N7a >/dev/null; $AIW worktree $W --task N7b >/dev/null
A7=$(field N7a worktree); B7=$(field N7b worktree)
printf '\000\001n7a' > $A7/img.bin; commit $A7 "N7a"
printf '\000\001n7b' > $B7/img.bin; git -C $B7 mv b.txt moved.gen; git -C $B7 commit -qam "N7b"
$AIW merge $W --task N7a >/dev/null
r=$($AIW merge $W --task N7b); ok "N7 renamed-to-ignored file kept visible" 'has "$r" ignored_but_kept && has "$r" moved.gen'
printf '\000\001n7b' > $B7/img.bin; git -C $B7 add -A; git -C $B7 commit -qm "N7b again"
r=$($AIW merge $W --task N7b); ok "N7 merged with renamed file" 'has "$r" "\"merged\"" && git -C $C show HEAD:moved.gen && ! git -C $C show HEAD:b.txt'
# 以前的 starting 记录没有 launcher_pid
t N11 --files n11.txt; $AIW worktree $W --task N11 >/dev/null; WN11=$(field N11 worktree); echo 1 > $WN11/n11.txt; commit $WN11 "N11"
addrun task=N11 cwd=$WN11 log=$S/nope/x.log >/dev/null
r=$($AIW merge $W --task N11 2>&1); ok "old starting record closed, merged" 'has "$r" "\"merged\""'
# N10：已经被记为没启动的运行，执行进程不再跑
n=$(addrun result=failed cwd=$C log=$S/n10.log launcher_pid=999999)
python3 - <<PY
import json
json.dump({"n":$n,"label":"x","tool":"codex","model":"m","effort":None,"argv":["sh","-c","touch $S/n10.ran"],"cwd":"$C","cache_dir":"$S/cache/src/w1","log":"$S/n10.log","out":None,"capture_stdout":False,"timeout":10}, open('$S/n10.spec.json','w'))
PY
$AIW _exec $S/n10.spec.json >/dev/null 2>&1
ok "N10 closed run not revived" '[ ! -f $S/n10.ran ] && python3 -c "import json;d=json.load(open(\"$ST\"));assert d[\"runs\"][$n-1][\"result\"]==\"failed\""'
n=$(addrun cwd=$C log=$S/n10b.log launcher_pid=$$)
python3 - <<PY
import json
json.dump({"n":$n,"label":"x","tool":"codex","model":"m","effort":None,"argv":["sh","-c","touch $S/n10b.ran"],"cwd":"$C","cache_dir":"$S/cache/src/w1","log":"$S/n10b.log","out":None,"capture_stdout":False,"timeout":10}, open('$S/n10b.spec.json','w'))
PY
$AIW _exec $S/n10b.spec.json >/dev/null 2>&1
ok "N10 live starting run still executes" '[ -f $S/n10b.ran ] && python3 -c "import json;d=json.load(open(\"$ST\"));assert d[\"runs\"][$n-1][\"result\"]==\"ok\""'
# ---- 第三遍复查补的检查 ----
# 造一次文本冲突：$1 先合回，$2 撞上
clash() { t $1 --files $1.f; t $2 --files $2.f
  $AIW worktree $W --task $1 >/dev/null; $AIW worktree $W --task $2 >/dev/null
  local a=$(field $1 worktree) b=$(field $2 worktree)
  sed -i '' "s/^a3.*$/a3-$1/" $a/a.txt; commit $a "$1"; sed -i '' "s/^a3.*$/a3-$2/" $b/a.txt; commit $b "$2"
  $AIW merge $W --task $1 >/dev/null; $AIW merge $W --task $2 >/dev/null; }
# D2：文本冲突后再合回，说的是冲突而不是“先提交”
clash P1 P2; WP=$(field P2 worktree)
r=$($AIW merge $W --task P2 2>&1); ok "D2 re-merge repeats text conflict" 'has "$r" "还没有解决后的提交" && has "$r" "a.txt：两边都改了" && has "$r" "refs/aiw/P2-" && ! has "$r" "先提交到任务分支"'
ok "D2 status is conflict" '[ "$(field P2 status)" = "冲突" ]'
# D1a：人决定不做了
ok "D1 release refuses while dirty conflict" '! $AIW worktree $W --task P2 --release'
ok "D1 discard still refuses dirty tree" '! $AIW worktree $W --task P2 --release --discard'
git -C $WP reset -q --hard; git -C $WP clean -qfd
ok "D1 release without discard refused" '! $AIW worktree $W --task P2 --release'
ok "D1 empty without discard refused" '! $AIW merge $W --task P2 --empty'
ok "D1 cannot mark done directly" '! $AIW task $W P2 --step 完成 --status 完成'
r=$($AIW worktree $W --task P2 --release --discard 2>&1); ok "D1 release --discard works, backup kept" 'has "$r" released && has "$r" "refs/aiw/P2-" && [ "$(field P2 conflict)" = "None" ] && [ "$(field P2 status)" = "待做" ] && git -C $C rev-parse -q --verify "$(git -C $C for-each-ref --format="%(refname)" refs/aiw | grep P2-)"'
t P2 --step 完成 --status 完成
# D1b：解决的结果是保留需求分支上的版本
clash P3 P4; WP=$(field P4 worktree); git -C $WP reset -q --hard
r=$($AIW merge $W --task P4 --empty --discard 2>&1); ok "D1 empty --discard closes task" 'has "$r" "\"merged\"" && has "$r" backup && [ "$(field P4 status)" = "完成" ] && [ "$(field P4 conflict)" = "None" ]'
# D1c：解决并提交了，同样的内容又先进了需求分支
clash P5 P6; WP=$(field P6 worktree); printf 'a1-T8-T9\na2\na3-P6\na0\n' > $WP/a.txt; cp $WP/a.txt $S/p6.txt; commit $WP "P6 resolved"
cp $S/p6.txt $C/a.txt; git -C $C commit -qam "same content landed first"
r=$($AIW merge $W --task P6 2>&1); ok "D1 resolved-then-duplicated reports empty" 'has "$r" "\"empty\""'
r=$($AIW merge $W --task P6 --empty 2>&1); ok "D1 plain --empty then closes it" 'has "$r" "\"merged\"" && [ "$(field P6 status)" = "完成" ]'
# D1d：没有冲突时不能用 --discard
t P7 --files p7.f; $AIW worktree $W --task P7 >/dev/null; WP=$(field P7 worktree)
ok "D1 discard refused without conflict (merge)" '! $AIW merge $W --task P7 --empty --discard'
ok "D1 discard refused without conflict (release)" '! $AIW worktree $W --task P7 --release --discard'
# D3：建到一半留下的锁
setfield P7 base None; rm $WP/a.txt; lock=$(cd $WP && git rev-parse --path-format=absolute --git-path index.lock); : > $lock
r=$($AIW worktree $W --task P7 2>&1); ok "D3 lock file named in error" 'has "$r" "index.lock"'
rm $lock; r=$($AIW worktree $W --task P7 2>&1); ok "D3 recovers once lock removed" '[ -f $WP/a.txt ] && [ "$(field P7 base)" != "None" ]'
git -C $C worktree lock --reason initializing $WP; rm -rf "${WP:?}"
r=$($AIW worktree $W --task P7 2>&1); ok "D3 locked missing worktree recreated" 'has "$r" "\"created\": true" && [ -f $WP/a.txt ]'
$AIW merge $W --task P7 --empty >/dev/null
# D4：不作数的执行进程不删回答文件
n=$(addrun result=failed cwd=$C log=$S/d4.log launcher_pid=999999); echo answer > $S/d4.md
python3 - <<PY
import json
json.dump({"n":$n,"label":"x","tool":"codex","model":"m","effort":None,"argv":["true"],"cwd":"$C","cache_dir":"$S/cache/src/w1","log":"$S/d4.log","out":"$S/d4.md","capture_stdout":False,"timeout":10}, open('$S/d4.spec.json','w'))
PY
$AIW _exec $S/d4.spec.json >/dev/null 2>&1
ok "D4 abandoned exec keeps answer file" '[ "$(cat $S/d4.md)" = "answer" ]'
# ---- 第四遍复查补的检查 ----
# E1：--discard 遇到没提交的改动，不能叫人提交；带着冲突标记的提交合不回
clash Q1 Q2; WQ=$(field Q2 worktree)
r=$($AIW merge $W --task Q2 --empty --discard 2>&1); ok "E1 discard on dirty tree says clear, not commit" 'has "$r" "不要提交" && has "$r" "refs/aiw/Q2-" && ! has "$r" "先提交到任务分支"'
git -C $WQ commit -qam "Q2 with markers"
r=$($AIW merge $W --task Q2 2>&1); ok "E1 commit with markers cannot merge" 'has "$r" "还带着冲突标记" && has "$r" "a.txt" && [ "$(field Q2 status)" != "完成" ] && ! git -C $C grep -q "^<<<<<<< " aiw/w1 -- a.txt'
sed -i '' -e '/^<<<<<<< /d' -e '/^=======$/d' -e '/^>>>>>>> /d' -e '/^a3-Q1$/d' $WQ/a.txt; commit $WQ "Q2 resolved"
r=$($AIW merge $W --task Q2 2>&1); ok "E1 merges once markers are gone" 'has "$r" "\"merged\"" && [ "$(field Q2 conflict)" = "None" ]'
# E2：解决后的提交被退掉，还认得出冲突没解决
clash Q3 Q4; WQ=$(field Q4 worktree)
sed -i '' -e '/^<<<<<<< /d' -e '/^=======$/d' -e '/^>>>>>>> /d' -e '/^a3-Q3$/d' $WQ/a.txt; commit $WQ "Q4 resolved"; echo x > $WQ/stray.txt
ok "E2 merge refused by stray file" '! $AIW merge $W --task Q4'
rm $WQ/stray.txt; git -C $WQ reset -q --hard HEAD~1
r=$($AIW merge $W --task Q4 2>&1); ok "E2 conflict still known after resolution undone" 'has "$r" "还没有解决后的提交" && has "$r" "refs/aiw/Q4-"'
ok "E2 plain --empty still refused" '! $AIW merge $W --task Q4 --empty'
# E3：让出之后步骤也回到待做
r=$($AIW worktree $W --task Q4 --release --discard 2>&1); ok "E3 released task shows 待做 / 待做" 'has "$r" released && [ "$(field Q4 step)" = "待做" ] && [ "$(field Q4 status)" = "待做" ]'
t Q4 --step 完成 --status 完成
# ---- 第五遍复查补的检查 ----
resolve() { sed -i '' -e '/^<<<<<<< /d' -e '/^=======$/d' -e '/^>>>>>>> /d' -e "/^a3-$2\$/d" $1/a.txt; }
# F3：提交已经进了需求分支，只是目录不干净
t R3 --files r3.f; $AIW worktree $W --task R3 >/dev/null; WR=$(field R3 worktree)
echo 1 > $WR/r3.f; commit $WR "R3"; tipR=$(git -C $WR rev-parse HEAD)
setfield R3 merging "'$tipR'"; git -C $C merge -q --ff-only $tipR; echo x > $WR/stray.txt
r=$($AIW merge $W --task R3 2>&1); ok "F3 landed task with stray file is not called unmerged" 'has "$r" "已经在需求分支里了" && has "$r" stray.txt && [ "$(field R3 merging)" = "$tipR" ]'
rm $WR/stray.txt; r=$($AIW merge $W --task R3 2>&1); ok "F3 finishes once tree is clean" 'has "$r" "\"merged\"" && [ "$(field R3 status)" = "完成" ]'
# F2：带着标记的提交，需求分支又前进了，也合不回
clash R4 R5; WR=$(field R5 worktree); git -C $WR commit -qam "R5 with markers"; tipR=$(git -C $WR rev-parse HEAD)
t R6 --files r6.f; $AIW worktree $W --task R6 >/dev/null; W6=$(field R6 worktree); echo 1 > $W6/r6.f; commit $W6 "R6"; $AIW merge $W --task R6 >/dev/null
r=$($AIW merge $W --task R5 2>&1); ok "F2 markers caught before rebasing" 'has "$r" "还带着冲突标记" && [ "$(git -C $WR rev-parse HEAD)" = "$tipR" ]'
resolve $WR R4; commit $WR "R5 resolved"
r=$($AIW merge $W --task R5 2>&1); ok "F2 resolved task rebases" 'has "$r" "\"rebased\""'
$AIW test $W --task R5 --merged >/dev/null 2>&1
r=$($AIW merge $W --task R5 2>&1); ok "F2 merged after test, record cleared" 'has "$r" "\"merged\"" && [ "$(field R5 conflict)" = "None" ] && ! git -C $C grep -q "^>>>>>>> " aiw/w1 -- a.txt'
# F1：解决后的文件里本来就该有 <<<<<<< 这样的行（放最后：之后 check.sh 会不过）
clash R1 R2; WR=$(field R2 worktree); resolve $WR R1; printf '<<<<<<< ours\n>>>>>>> theirs\n' >> $WR/a.txt; commit $WR "R2 documents markers"
r=$($AIW merge $W --task R2 2>&1); ok "F1 legitimate marker-like lines do not block" 'has "$r" "\"merged\"" && git -C $C grep -q "^<<<<<<< ours" aiw/w1 -- a.txt'
python3 - <<PY
import subprocess,time,json
t0=time.time()
for i in range(1,26):
    subprocess.run(["$AIW","task","$W","Z%d"%i,"--after"]+["Z%d"%j for j in range(1,i)],capture_output=True)
t1=time.time(); subprocess.run(["$AIW","ready","$W"],capture_output=True); print("ready with 25 chained tasks: %.2fs"%(time.time()-t1))
PY
echo "pass=$pass fail=$fail"
echo "现场留在 $S"
[ "$fail" = 0 ]
