import unittest, tempfile, pathlib, subprocess, uuid
from unittest.mock import patch
import worker
class Test(unittest.TestCase):
    def test_identity(self):
        self.assertTrue(worker.validate_identity("test-space","owner/repo"))
        self.assertFalse(worker.validate_identity("../space","owner/repo"))
        self.assertFalse(worker.validate_identity("space","owner/.."))
    def test_environment(self):
        with tempfile.TemporaryDirectory() as d,patch.dict("os.environ",{"GH_TOKEN":"secret","MIATA_WORKER_TOKEN":"secret"}):
            env=worker.environment(pathlib.Path(d)/"home")
            self.assertNotIn("GH_TOKEN",env);self.assertNotIn("MIATA_WORKER_TOKEN",env)
    def test_wrong_context(self):
        with patch.dict("os.environ",{"CODESPACES":"false"}):
            self.assertEqual(worker.main(),2)
    def test_normalize(self):
        self.assertEqual(worker.normalize_origin("https://github.com/a/b.git"),"a/b")
    def test_run_fixture(self):
        with tempfile.TemporaryDirectory() as d:
            root=pathlib.Path(d)
            source=root/"source";source.mkdir()
            subprocess.run(["git","init","-q",str(source)],check=True)
            (source/"input.txt").write_text("fixture")
            subprocess.run(["git","-C",str(source),"add","."],check=True)
            subprocess.run(["git","-C",str(source),"-c","user.name=Fixture","-c","user.email=fixture@example.invalid","commit","-qm","fixture"],check=True)
            subprocess.run(["git","-C",str(source),"remote","add","origin","https://github.com/owner/repo.git"],check=True)
            binary=root/"fake-agent"
            binary.write_text("#!/bin/sh\nprintf 'result' > output.txt\nprintf '{\"type\":\"step\"}\\n'\n")
            binary.chmod(0o700)
            lease=str(uuid.uuid4())
            reports=[]
            def fake_report(base,token,lease,phase,events,exit_code=None):
                reports.append((phase,exit_code));return "continue"
            with patch.object(worker,"install",return_value=binary),patch.object(worker,"report",side_effect=fake_report):
                result=worker.run_agent({"repository":"owner/repo"},"x",{"lease":lease,"goal":"fixture","seconds":30,"inferenceKey":"x"*72},source,root)
            self.assertEqual(result,0)
            self.assertEqual(reports[-1],("succeeded",0))
            self.assertIn(b"output.txt",(root/"jobs"/lease/"changes.patch").read_bytes())
            self.assertFalse((source/"output.txt").exists())
if __name__=="__main__":unittest.main()
