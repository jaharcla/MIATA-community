#!/usr/bin/env python3
"""MIATA enrolled Codespace worker."""
import fcntl,json,os,pathlib,re,selectors,signal,subprocess,sys,time,urllib.request,uuid
ORIGIN=os.environ.get("MIATA_ORIGIN", "http://127.0.0.1:20128")
MODEL="codex/gpt-6-luna"
VERSION="1.19.4"
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*args,**kwargs):return None
OPENER=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
def request(payload,token):
    req=urllib.request.Request(ORIGIN+"/v1/native-worker",data=json.dumps(payload).encode(),
        headers={"Content-Type":"application/json","Authorization":"Bearer "+token},method="POST")
    with OPENER.open(req,timeout=8) as response:
        data=response.read(16385)
        if len(data)>16384:raise ValueError("response")
        return json.loads(data)
def environment(home):
    home.mkdir(parents=True,exist_ok=True,mode=0o700)
    return {"HOME":str(home),"PATH":"/usr/local/bin:/usr/bin:/bin","LANG":"C.UTF-8",
            "GIT_CONFIG_NOSYSTEM":"1","GIT_TERMINAL_PROMPT":"0","OPENCODE_DISABLE_AUTOUPDATE":"true",
            "OPENCODE_DISABLE_PROJECT_CONFIG":"true"}
def command(args,env,cwd=None,timeout=60):
    return subprocess.run(args,env=env,cwd=cwd,check=True,capture_output=True,timeout=timeout)
def install(root,env,timeout):
    runtime=root/"runtime"
    binary=runtime/"node_modules/.bin/opencode"
    if not binary.exists():
        runtime.mkdir(exist_ok=True,mode=0o700)
        command(["npm","install","--prefix",str(runtime),"--no-audit","--no-fund","opencode-ai@"+VERSION],env,timeout=timeout)
    if command([str(binary),"--version"],env,timeout=15).stdout.decode().strip()!=VERSION:
        raise ValueError("unexpected agent version")
    return binary
def validate_identity(name,repo):
    return bool(re.fullmatch(r"[A-Za-z0-9-]{1,160}",name) and re.fullmatch(r"[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}",repo) and all(x not in (".","..") for x in repo.split("/")))
def normalize_origin(url):
    return url.removeprefix("https://github.com/").removeprefix("git@github.com:").removesuffix(".git")
def report(base,token,lease,phase,events,exit_code=None):
    payload={**base,"action":"report","lease":lease,"phase":phase,"events":events}
    if exit_code is not None:payload["exit"]=exit_code
    return request(payload,token).get("action")
def terminate(proc):
    if proc.poll() is None:
        os.killpg(proc.pid,signal.SIGTERM)
        try:proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid,signal.SIGKILL);proc.wait()
def run_agent(base,token,assignment,source,root):
    lease=assignment["lease"];uuid.UUID(lease)
    goal=assignment["goal"];seconds=assignment["seconds"];key=assignment["inferenceKey"]
    if not isinstance(goal,str) or not 0<len(goal.encode())<=2048 or not isinstance(seconds,int) or not 0<seconds<=1800 or not isinstance(key,str) or len(key)!=72:raise ValueError("assignment")
    deadline=time.monotonic()+seconds
    job=root/"jobs"/lease;job.mkdir(parents=True,exist_ok=False,mode=0o700)
    env=environment(job/"home");events=0;proc=None
    try:
        if report(base,token,lease,"installing",0)!="continue":return 1
        import concurrent.futures
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            future=executor.submit(install,root,env,max(1,min(90,int(deadline-time.monotonic()))))
            while not future.done():
                time.sleep(3)
                if time.monotonic()>=deadline:raise TimeoutError()
                if report(base,token,lease,"installing",0)!="continue":raise RuntimeError("lease ended")
            binary=future.result()
        origin=command(["git","-C",str(source),"remote","get-url","origin"],env,timeout=10).stdout.decode().strip()
        if normalize_origin(origin).lower()!=base["repository"].lower():raise ValueError("workspace mismatch")
        work=job/"workspace"
        command(["git","clone","--no-hardlinks","--no-checkout",str(source),str(work)],env,timeout=max(1,min(45,int(deadline-time.monotonic()))))
        command(["git","-C",str(work),"checkout","--detach","HEAD"],env,timeout=max(1,min(30,int(deadline-time.monotonic()))))
        config=job/"opencode.json"
        config.write_text(json.dumps({"provider":{"miata":{"name":"MIATA","npm":"@ai-sdk/openai-compatible",
           "options":{"baseURL":ORIGIN+"/v1/native-agent","apiKey":"{env:MIATA_AGENT_KEY}"},
           "models":{MODEL:{"name":"MIATA Codex"}}}},"enabled_providers":["miata"],
           "permission":{"*":"deny","read":"allow","edit":"allow","glob":"allow","grep":"allow","list":"allow",
             "external_directory":"deny","bash":"deny","task":"deny","webfetch":"deny","websearch":"deny"}}))
        env["OPENCODE_CONFIG"]=str(config);env["MIATA_AGENT_KEY"]=key
        if time.monotonic()>=deadline or report(base,token,lease,"running",0)!="continue":return 1
        proc=subprocess.Popen([str(binary),"run","--pure","--format","json","--model","miata/"+MODEL,"--",goal],
            cwd=work,env=env,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,start_new_session=True)
        sel=selectors.DefaultSelector();sel.register(proc.stdout,selectors.EVENT_READ)
        next_report=time.monotonic()+5;buf=b""
        while proc.poll() is None:
            if time.monotonic()>=deadline:raise TimeoutError()
            for file,_ in sel.select(timeout=1):
                chunk=os.read(file.fileobj.fileno(),4096)
                if chunk:
                    buf+=chunk
                    if len(buf)>262144:raise ValueError("event limit")
                    while b"\n" in buf:
                        line,buf=buf.split(b"\n",1)
                        try:
                            if isinstance(json.loads(line),dict):events+=1
                        except ValueError:pass
                else:sel.unregister(file.fileobj)
            if time.monotonic()>=next_report:
                if report(base,token,lease,"running",events)!="continue":raise RuntimeError("lease ended")
                next_report=time.monotonic()+5
        code=proc.wait()
        command(["git","-C",str(work),"add","-N","--","."],env,timeout=10)
        patch=command(["git","-C",str(work),"diff","--binary"],env,timeout=10).stdout
        if len(patch)<=2_097_152:(job/"changes.patch").write_bytes(patch)
        report(base,token,lease,"succeeded" if code==0 else "failed",events,0 if code==0 else max(-255,min(255,code)))
        return code
    except Exception:
        if proc:terminate(proc)
        try:report(base,token,lease,"failed",events,1)
        except Exception:pass
        return 1
    finally:
        if proc:terminate(proc)
def main():
    name=os.environ.get("CODESPACE_NAME","");repo=os.environ.get("GITHUB_REPOSITORY","")
    token=os.environ.pop("MIATA_WORKER_TOKEN","")
    if os.environ.get("CODESPACES")!="true" or not validate_identity(name,repo) or len(token)!=72:return 2
    root=pathlib.Path.home()/".miata-cloud";root.mkdir(exist_ok=True,mode=0o700)
    with (root/"worker.lock").open("w") as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return 0
        base={"name":name,"repository":repo,"worker":str(uuid.uuid4())}
        source=pathlib.Path(sys.argv[1] if len(sys.argv)>1 else os.getcwd()).resolve()
        until=time.monotonic()+180
        while time.monotonic()<until:
            try:assignment=request({**base,"action":"poll"},token)
            except Exception:
                time.sleep(5);continue
            action=assignment.get("action")
            if action=="run":return run_agent(base,token,assignment,source,root)
            if action=="exit":return 0
            if action!="wait":return 2
            time.sleep(5)
    return 1
if __name__=="__main__":
    try:sys.exit(main())
    except Exception:sys.exit(1)
