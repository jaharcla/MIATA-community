import tempfile, unittest, uuid, subprocess
from pathlib import Path
from miata_agent_worktree import prepare, git

class WorktreeTests(unittest.TestCase):
    def test_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo=Path(tmp)/"repo"; repo.mkdir()
            git(repo,"init"); git(repo,"config","user.name","Fixture")
            git(repo,"config","user.email","fixture@example.invalid")
            (repo/"file.txt").write_text("base")
            git(repo,"add","file.txt"); git(repo,"commit","-m","base")
            base=git(repo,"rev-parse","HEAD")
            run=str(uuid.uuid4()); a=str(uuid.uuid4()); b=str(uuid.uuid4())
            root=Path(tmp)/"worktrees"
            first=prepare(repo,root,run,a,base); second=prepare(repo,root,run,b,base)
            (Path(first["path"])/"file.txt").write_text("A")
            self.assertEqual((Path(second["path"])/"file.txt").read_text(),"base")
            self.assertEqual((repo/"file.txt").read_text(),"base")
            self.assertNotEqual(first["branch"],second["branch"])
            self.assertEqual(git(repo,"status","--porcelain"),"")
            with self.assertRaises(FileExistsError): prepare(repo,root,run,a,base)
            with self.assertRaises(ValueError): prepare(repo,root,run,str(uuid.uuid4()),"HEAD")
            with self.assertRaises(ValueError): prepare(repo,repo/"nested",run,str(uuid.uuid4()),base)
if __name__=="__main__": unittest.main()

