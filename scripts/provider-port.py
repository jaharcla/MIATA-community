#!/usr/bin/env python3
"""Offline provider-port planner. Reads tracked upstream source only; never reads credentials."""
import argparse, hashlib, json, pathlib, subprocess, sys
ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = {
 "kiro": {
  "upstream": ["open-sse/executors/kiro.ts","open-sse/executors/kiro/eventstream.ts","open-sse/translator/request/openai-to-kiro.ts","open-sse/translator/response/kiro-to-openai.ts","open-sse/services/tokenRefresh/providers/kiro.ts","open-sse/services/kiroModels.ts","open-sse/services/kiroRegion.ts","src/lib/oauth/providers/kiro.ts"],
  "swift": ["KiroProvider","KiroStreaming","KiroCredentialLifecycle"],
  "tests": ["KiroStreamingTests","KiroCredentialLifecycleTests"],
  "checks": ["authorized refresh and region selection","request history and tool results","event stream fragmentation and errors","model discovery","live inference and streaming"]
 },
 "copilot": {
  "upstream": ["open-sse/services/githubCopilotModels.ts","open-sse/services/githubCopilotCapabilities.ts","open-sse/handlers/chatCore/copilotAutoModel.ts","open-sse/services/tokenRefresh/providers/copilot.ts","src/lib/providerModels/copilotDiscoveryToken.ts","open-sse/services/copilotModelRejections.ts"],
  "swift": ["CopilotProvider"],
  "tests": ["CopilotProviderTests"],
  "checks": ["Student SKU precedes free educational quota","visible catalog excludes hidden models","Auto retains hidden endpoint metadata","resolve Auto before validating selected model","refresh before discovery","live authorized inference and streaming"]
 }}
def git(repo,*args):
 return subprocess.check_output(["git","-C",str(repo),*args],stderr=subprocess.DEVNULL)
def digest(data): return hashlib.sha256(data).hexdigest()
def plan(repo, rev, provider):
 commit=git(repo,"rev-parse","--verify",rev+"^{commit}").decode().strip()
 spec=SPEC[provider]; upstream=[]
 for path in spec["upstream"]:
  try:
   data=git(repo,"show",commit+":"+path)
   upstream.append({"path":path,"sha256":digest(data),"bytes":len(data)})
  except subprocess.CalledProcessError: upstream.append({"path":path,"missing":True})
 swift=[]
 for name in spec["swift"]:
  p=ROOT/"Sources/MiataProvider"/(name+".swift")
  swift.append({"path":str(p.relative_to(ROOT)), "sha256":digest(p.read_bytes()) if p.is_file() else None})
 tests=[str((ROOT/"Tests/MiataProviderTests"/(n+".swift")).relative_to(ROOT)) for n in spec["tests"]]
 return {"provider":provider,"upstream_commit":commit,"upstream":upstream,"swift":swift,"tests":tests,"checks":[{"requirement":c,"status":"unverified"} for c in spec["checks"]],"status":"review_required","license_review_required":True}
def main():
 p=argparse.ArgumentParser(description=__doc__); p.add_argument("--upstream",required=True,type=pathlib.Path); p.add_argument("--rev",default="HEAD"); p.add_argument("--provider",choices=[*SPEC,"all"],default="all"); p.add_argument("--out",type=pathlib.Path,required=True); p.add_argument("--test",action="store_true"); a=p.parse_args()
 try: reports=[plan(a.upstream,a.rev,k) for k in (SPEC if a.provider=="all" else [a.provider])]
 except subprocess.CalledProcessError: p.error("upstream revision unavailable; refusing to substitute another revision")
 a.out.mkdir(parents=True,exist_ok=True)
 for r in reports:
  f=a.out/(r["provider"]+".json"); f.write_text(json.dumps(r,indent=2)+"\n")
  print(f"{r['provider']}: {sum('sha256' in s for s in r['upstream'])}/{len(r['upstream'])} upstream files found; {f}")
 if a.test:
  for r in reports:
   for name in SPEC[r["provider"]]["tests"]:
    subprocess.run(["swift","test","--jobs","2","--filter",name],cwd=ROOT,check=True)
 return 0
if __name__=="__main__": sys.exit(main())

