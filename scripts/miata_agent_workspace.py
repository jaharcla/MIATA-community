"""Scoped MIATA Agent node execution. Only a locally enrolled repository is exposed."""
import argparse, hashlib, json, os, pathlib, re, resource, subprocess, sys, uuid
from miata_agent_worktree import prepare, git

LIMIT=4096
def run(args):
    return subprocess.run(args,check=True,capture_output=True,text=True,timeout=60).stdout.strip()

def bound_path(worktree, value):
    if not isinstance(value,str) or not value or len(value)>512 or "\\" in value:
        raise ValueError("Invalid relative path")
    rel=pathlib.PurePosixPath(value)
    if rel.is_absolute() or any(p.startswith(".") or p in ("..","") for p in rel.parts):
        raise ValueError("Hidden or escaping path")
    path=worktree.joinpath(*rel.parts)
    for item in [path,*path.parents]:
        if item==worktree: break
        if item.is_symlink(): raise ValueError("Symlink rejected")
    if not path.resolve().is_relative_to(worktree): raise ValueError("Escaping path")
    if path.suffix.lower() in (".pem",".key",".p12",".pfx",".env") or "credential" in path.name.lower() or "secret" in path.name.lower():
        raise ValueError("Sensitive path")
    return path

def digest(w):
    h=hashlib.sha256()
    files=git(w,"ls-files","--cached","--others","--exclude-standard","-z").split("\0")
    for name in sorted(set(files)):
        if not name: continue
        p=w/name
        if p.is_symlink(): raise ValueError("Symlink not supported")
        h.update(name.encode()+b"\0")
        if p.exists():
            if not p.is_file() or p.stat().st_size>2*1024*1024: raise ValueError("File exceeds limit")
            h.update(p.read_bytes())
        else: h.update(b"<deleted>")
        h.update(b"\0")
    return h.hexdigest()

def sandbox_test(w):
    # Execute only the locally configured suite; no network, home, credentials or host workspace mount.
    args=["bwrap","--unshare-all","--die-with-parent","--new-session","--clearenv",
          "--ro-bind","/usr","/usr","--ro-bind","/lib","/lib","--ro-bind","/lib64","/lib64",
          "--proc","/proc","--dev","/dev","--tmpfs","/tmp","--dir","/home",
          "--ro-bind",str(w),"/workspace","--chdir","/workspace",
          "--setenv","PATH","/usr/bin","--setenv","HOME","/tmp","--setenv","PYTHONDONTWRITEBYTECODE","1",
          "/usr/bin/python3","-B","-m","unittest","discover","-s","tests"]
    def limits():
        resource.setrlimit(resource.RLIMIT_CPU,(20,20))
        resource.setrlimit(resource.RLIMIT_AS,(512*1024*1024,512*1024*1024))
        resource.setrlimit(resource.RLIMIT_FSIZE,(1024*1024,1024*1024))
        resource.setrlimit(resource.RLIMIT_NPROC,(64,64))
    import tempfile
    with tempfile.TemporaryFile() as f:
        p=subprocess.run(args,stdout=f,stderr=subprocess.STDOUT,timeout=30,preexec_fn=limits)
        f.seek(0); output=f.read(LIMIT).decode("utf-8","replace")
    # A zero-test suite is not evidence.
    count=re.search(r"Ran (\d+) tests?",output)
    return {"passed":p.returncode==0 and count is not None and int(count.group(1))>0,
            "exitCode":p.returncode,"output":output,"digest":digest(w),"testCount":int(count.group(1)) if count else 0}

def own_worktree(repo,root,rid,wid,base):
    w=root/rid/wid
    branch="miata-agent/"+rid+"/"+wid
    if not w.exists():
        prepare(repo,root,rid,wid,base)
    if w.resolve()!=w or git(w,"rev-parse","--show-toplevel")!=str(w) or git(w,"branch","--show-current")!=branch:
        raise ValueError("Worktree identity mismatch")
    git(w,"merge-base","--is-ancestor",base,"HEAD")
    return w

def publish(w, expected):
    if not re.fullmatch(r"[0-9a-f]{64}",expected) or digest(w)!=expected:
        raise ValueError("Tested revision changed")
    git(w,"add","-A","--",".")
    if git(w,"status","--porcelain"):
        git(w,"-c","core.hooksPath=/dev/null","-c","commit.gpgsign=false","-c","user.name=MIATA Agent","-c","user.email=agent@example.invalid","commit","-m","MIATA verified worker revision")
    if digest(w)!=expected: raise ValueError("Published revision changed")
    return {"commit":git(w,"rev-parse","HEAD"),"digest":expected}

def sync(repo,root,rid,w,base,dependencies):
    if not isinstance(dependencies,list) or len(dependencies)>8: raise ValueError("Invalid dependencies")
    if git(w,"status","--porcelain"): raise ValueError("Publish or reconcile local edits before integrating")
    commits=[]
    for dep in dependencies:
        wid=str(uuid.UUID(dep["worker"])); commit=dep["commit"]
        if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}",commit): raise ValueError("Invalid commit")
        source=own_worktree(repo,root,rid,wid,base)
        if git(source,"rev-parse","HEAD")!=commit: raise ValueError("Dependency revision changed")
        git(w,"merge-base","--is-ancestor",base,commit)
        commits.append(commit)
    for commit in commits:
        try:
            git(w,"-c","core.hooksPath=/dev/null","-c","commit.gpgsign=false","-c","user.name=MIATA Agent","-c","user.email=agent@example.invalid","merge","--no-edit",commit)
        except subprocess.CalledProcessError:
            # Abort only the merge just attempted; never reset production or discard pre-existing edits.
            try: git(w,"merge","--abort")
            except subprocess.CalledProcessError: pass
            raise ValueError("Dependency merge conflict")
    return {"integrated":commits,"digest":digest(w)}

SOURCE_SUFFIXES={".py",".txt",".md",".json",".swift",".rs",".go",".c",".h",".cc",".cpp",".hpp",".ts",".tsx",".js",".jsx",".css",".html",".toml",".yaml",".yml",".java",".kt",".sql",".xml"}
def icm_report(w):
    entry=w/"AGENTS.md"
    if not entry.is_file() or entry.is_symlink():
        return {"passed":False,"issues":["Missing root AGENTS.md"],"entry":"AGENTS.md"}
    try:
        if entry.stat().st_size>65536:raise ValueError("Entry limit")
        content=entry.read_text(encoding="utf-8")
        routes=[]
        for target in ("ICM/AGENTS.md","ICM/CONTEXT.md","CONTEXT.md"):
            if target in content and (w/target).is_file():routes.append(target)
        if not routes:return {"passed":False,"entry":"AGENTS.md","issues":["Entry must route to existing ICM/AGENTS.md, ICM/CONTEXT.md or CONTEXT.md"]}
        reachable=set();todo=["AGENTS.md"]+routes;issues=[]
        while todo and len(reachable)<128:
            name=todo.pop(0)
            if name in reachable:continue
            f=bound_path(w,name)
            if not f.is_file() or f.stat().st_size>262144:
                issues.append("Missing or oversized context file: "+name);continue
            reachable.add(name)
            text=f.read_text(encoding="utf-8")
            if not text.strip():issues.append("Empty context file: "+name)
            for link in re.findall(r"\]\(([^)\s]+)\)",text):
                link=link.split("#",1)[0]
                if not link or "://" in link or link.startswith(("mailto:","data:")):continue
                candidate=(f.parent/link).resolve()
                if not candidate.is_relative_to(w):
                    issues.append("Escaping context link: "+name);continue
                rel=candidate.relative_to(w).as_posix()
                try:resolved=bound_path(w,rel)
                except ValueError:issues.append("Invalid context link: "+name);continue
                if not resolved.exists():issues.append("Broken context link: "+rel)
                elif resolved.is_file() and resolved.suffix.lower()==".md" and (rel.startswith("ICM/") or resolved.name in ("AGENTS.md","CONTEXT.md","STATUS.md")):
                    todo.append(rel)
        if todo:issues.append("Context traversal limit exceeded")
        if not any(pathlib.PurePosixPath(n).name.lower() in ("status.md","context.md") for n in reachable):
            issues.append("No reachable context/status contract")
        return {"passed":not issues,"entry":"AGENTS.md","routes":routes,"reachable":sorted(reachable),"issues":issues[:20]}
    except (OSError,UnicodeError,ValueError):
        return {"passed":False,"entry":"AGENTS.md","issues":["Context inspection failed"]}
def is_context_path(w,p):
    rel=p.relative_to(w)
    return p.suffix.lower()==".md" and (rel.parts[0]=="ICM" or p.name in ("AGENTS.md","CONTEXT.md","STATUS.md"))
def editable(w,p):
    if p.name in ("Makefile","Dockerfile") or p.suffix.lower() not in SOURCE_SUFFIXES:
        raise ValueError("Unsupported edit")
    parts=p.relative_to(w).parts
    if any(part in ("test","tests","__tests__") for part in parts) or re.search(r"(^test_|_test\.|\.(test|spec)\.)",p.name):
        raise ValueError("Acceptance tests are immutable")
    if not is_context_path(w,p) and not icm_report(w)["passed"]:
        raise ValueError("Establish and validate ICM before code changes")
def text_write(p,text):
    if len(text.encode())>2*1024*1024: raise ValueError("File exceeds limit")
    p.parent.mkdir(parents=True,exist_ok=True)
    import tempfile
    with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as f:
        f.write(text.encode());temp=f.name
    try:os.replace(temp,p)
    finally:
        if os.path.exists(temp):os.unlink(temp)
def visible_paths(w,prefix=""):
    if not isinstance(prefix,str) or len(prefix)>512: raise ValueError("Invalid prefix")
    for name in git(w,"ls-files","--cached","--others","--exclude-standard","-z").split("\0"):
        if not name or not name.startswith(prefix):continue
        try:
            p=bound_path(w,name)
            if p.is_file():yield name,p
        except (ValueError,OSError):continue
def page_number(a,key,default,maximum):
    v=a.get(key,default)
    if type(v)!=int or not 0<=v<=maximum:raise ValueError("Invalid page")
    return v
def execute(repo, root, base, data):
    rid=str(uuid.UUID(data["run"])); wid=str(uuid.UUID(data["worker"]))
    repo=pathlib.Path(repo).resolve(strict=True); root=pathlib.Path(root).resolve()
    w=own_worktree(repo,root,rid,wid,base)
    action=data["action"]; a=data.get("args",{})
    if action=="icm":
        return icm_report(w)
    if action=="publish":
        if not icm_report(w)["passed"]:raise ValueError("ICM validation failed")
        return publish(w,a["digest"])
    if action=="sync":
        return sync(repo,root,rid,w,base,a["dependencies"])
    if action=="list":
        offset=page_number(a,"offset",0,100000)
        paths=[n for n,_ in visible_paths(w,a.get("prefix",""))]
        page=paths[offset:offset+100]
        return {"paths":page,"nextOffset":offset+len(page) if offset+len(page)<len(paths) else None}
    if action=="read":
        p=bound_path(w,a["path"])
        if p.stat().st_size>2*1024*1024:raise ValueError("File exceeds limit")
        text=p.read_text(encoding="utf-8")
        offset=page_number(a,"offset",0,len(text))
        chunk=text[offset:offset+2048]
        while len(chunk.encode())>LIMIT:chunk=chunk[:len(chunk)//2]
        end=offset+len(chunk)
        return {"text":chunk,"truncated":end<len(text),"nextOffset":end if end<len(text) else None}
    if action=="search":
        query=a["query"]
        if not isinstance(query,str) or not query or len(query.encode())>512:raise ValueError("Invalid query")
        offset=page_number(a,"offset",0,100000)
        matches=[];scanned=0;seen=0
        for name,p in visible_paths(w,a.get("prefix","")):
            if seen<offset:seen+=1;continue
            if scanned>=200 or len(matches)>=20:break
            scanned+=1;seen+=1
            if p.suffix.lower() not in SOURCE_SUFFIXES or p.stat().st_size>262144:continue
            try:lines=p.read_text(encoding="utf-8").splitlines()
            except UnicodeError:continue
            for i,line in enumerate(lines,1):
                if query in line:
                    matches.append({"path":name,"line":i,"text":line[:180]})
                    if len(matches)>=20:break
        return {"matches":matches,"nextOffset":seen if scanned>=200 or len(matches)>=20 else None}
    if action=="write":
        p=bound_path(w,a["path"]);editable(w,p);content=a["text"]
        if not isinstance(content,str) or len(content.encode())>LIMIT:raise ValueError("Edit exceeds limit")
        text_write(p,content)
        return {"written":p.relative_to(w).as_posix(),"digest":digest(w)}
    if action=="replace":
        p=bound_path(w,a["path"]);editable(w,p)
        old=a["old"];new=a["new"];expected=a.get("count",1)
        if not isinstance(old,str) or not old or not isinstance(new,str) or len(old.encode())+len(new.encode())>LIMIT or type(expected)!=int or not 1<=expected<=20:
            raise ValueError("Invalid replacement")
        if p.stat().st_size>2*1024*1024:raise ValueError("File exceeds limit")
        text=p.read_text(encoding="utf-8")
        if text.count(old)!=expected:raise ValueError("Replacement count mismatch")
        text_write(p,text.replace(old,new))
        return {"written":p.relative_to(w).as_posix(),"replacements":expected,"digest":digest(w)}
    if action=="diff":
        return {"diff":git(w,"diff","--no-ext-diff","--no-textconv","HEAD","--")[:LIMIT],
                "status":git(w,"status","--porcelain")[:LIMIT],"digest":digest(w)}
    if action=="test":
        result=sandbox_test(w)
        report=icm_report(w)
        result["icm"]=report
        result["passed"]=bool(result["passed"] and report["passed"])
        return result
    raise ValueError("Unknown operation")

def execute_fenced(repo,root,base,data):
    import fcntl,sqlite3,time
    required={"run","worker","action","args","operationID","fence","expires","goalRevision"}
    if set(data)!=required:raise ValueError("Fenced operation required")
    run_id=str(uuid.UUID(data["run"]));worker=str(uuid.UUID(data["worker"]));op=str(uuid.UUID(data["operationID"]))
    fence=data["fence"];revision=data["goalRevision"];expiry=data["expires"]
    if type(fence)!=int or not 1<=fence<=1024 or type(revision)!=int or not 1<=revision<=9 or type(expiry) not in (int,float):
        raise ValueError("Invalid fence")
    if not isinstance(data["args"],dict):raise ValueError("Invalid args")
    root=pathlib.Path(root).resolve()
    root.mkdir(parents=True,exist_ok=True,mode=0o700)
    fingerprint=hashlib.sha256(json.dumps([str(pathlib.Path(repo).resolve()),base,run_id,worker,revision,fence,data["action"],data["args"]],sort_keys=True,separators=(",",":")).encode()).hexdigest()
    with (root/"executor.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        with sqlite3.connect(root/"execution.sqlite3",timeout=5) as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("PRAGMA synchronous=FULL")
            db.execute("CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY,run TEXT NOT NULL,worker TEXT NOT NULL,revision INTEGER NOT NULL,fence INTEGER NOT NULL,fingerprint TEXT NOT NULL,state TEXT NOT NULL,result TEXT,UNIQUE(run,worker,fence))")
            db.commit()
            existing=db.execute("SELECT fingerprint,state,result FROM operations WHERE id=?",(op,)).fetchone()
            if existing:
                if existing[0]!=fingerprint:raise ValueError("Operation identity conflict")
                if existing[1]!="succeeded":raise ValueError("Uncertain operation requires reconciliation")
                return json.loads(existing[2])
            if not time.time()<expiry<=time.time()+1800:raise ValueError("Lease expired or invalid")
            prior=db.execute("SELECT MAX(fence),MAX(revision) FROM operations WHERE run=? AND worker=?",(run_id,worker)).fetchone()
            if prior[0] is not None and (fence<=prior[0] or revision<prior[1]):raise ValueError("Stale fence")
            if db.execute("SELECT 1 FROM operations WHERE run=? AND worker=? AND state!='succeeded'",(run_id,worker)).fetchone():
                raise ValueError("Uncertain operation requires reconciliation")
            db.execute("INSERT INTO operations VALUES(?,?,?,?,?,?,?,NULL)",(op,run_id,worker,revision,fence,fingerprint,"dispatched"))
            db.commit()
            try:
                result=execute(repo,root,base,{"run":run_id,"worker":worker,"action":data["action"],"args":data["args"]})
                encoded=json.dumps(result,ensure_ascii=True,separators=(",",":"))
                if len(encoded.encode())>16000:raise ValueError("Result limit")
                if time.time()>=expiry:raise ValueError("Lease expired during operation")
                db.execute("UPDATE operations SET state='succeeded',result=? WHERE id=?",(encoded,op));db.commit()
                return result
            except BaseException:
                db.execute("UPDATE operations SET state='uncertain' WHERE id=?",(op,));db.commit()
                raise

if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("--repo",required=True);p.add_argument("--root",required=True);p.add_argument("--base",required=True)
    a=p.parse_args()
    try:
        print(json.dumps(execute_fenced(a.repo,a.root,a.base,json.load(sys.stdin)),ensure_ascii=True))
    except Exception as e:
        message=str(e) if isinstance(e,ValueError) and str(e) in ("Establish and validate ICM before code changes","ICM validation failed","Acceptance tests are immutable","Replacement count mismatch") else type(e).__name__
        print(json.dumps({"error":message}));sys.exit(1)

