import tempfile, unittest, pathlib, uuid
from miata_agent_worktree import git
from miata_agent_workspace import execute

def icm_fixture(repo):
    (repo/"AGENTS.md").write_text("# Fixture\n[Context](CONTEXT.md)\n")
    (repo/"CONTEXT.md").write_text("# Context\nInputs: fixture; output: tested change; check: tests.\n")

class WorkspaceTests(unittest.TestCase):
    def test_paged_search_and_targeted_replacement(self):
        with tempfile.TemporaryDirectory() as tmp:
            d=pathlib.Path(tmp);repo=d/"repo";repo.mkdir()
            git(repo,"init");git(repo,"config","user.name","Fixture");git(repo,"config","user.email","fixture@example.invalid")
            (repo/"module.swift").write_text("let x = 1\n"+"// filler\n"*400+"let y = 2\n")
            (repo/"tests").mkdir();(repo/"tests"/"acceptance.swift").write_text("let immutable = 1\n")
            icm_fixture(repo)
            git(repo,"add",".");git(repo,"commit","-m","fixture")
            base=git(repo,"rev-parse","HEAD");rid=str(uuid.uuid4());wid=str(uuid.uuid4())
            def tool(action,args={}):return execute(repo,d/"trees",base,{"run":rid,"worker":wid,"action":action,"args":args})
            self.assertTrue(tool("icm")["passed"])
            first=tool("read",{"path":"module.swift"})
            self.assertTrue(first["truncated"])
            self.assertIn("let y = 2",tool("read",{"path":"module.swift","offset":first["nextOffset"]})["text"])
            self.assertEqual(tool("search",{"query":"let y"})["matches"][0]["line"],402)
            self.assertEqual(tool("replace",{"path":"module.swift","old":"let y = 2","new":"let y = 3"})["replacements"],1)
            self.assertIn("let y = 3",tool("diff")["diff"])
            self.assertIn("let y = 2",(repo/"module.swift").read_text())
            with self.assertRaises(ValueError):tool("replace",{"path":"module.swift","old":"let y = 2","new":"let y = 4"})
            with self.assertRaises(ValueError):tool("replace",{"path":"tests/acceptance.swift","old":"1","new":"2"})

    def test_edit_verify_and_isolate(self):
        with tempfile.TemporaryDirectory() as tmp:
            d=pathlib.Path(tmp); repo=d/"repo";repo.mkdir()
            git(repo,"init");git(repo,"config","user.name","Fixture");git(repo,"config","user.email","fixture@example.invalid")
            (repo/"calc.py").write_text("def add(a,b): return a-b\n")
            (repo/"tests").mkdir()
            (repo/"tests"/"test_calc.py").write_text("import unittest\nfrom calc import add\nclass T(unittest.TestCase):\n def test_add(self): self.assertEqual(add(2,3),5)\n")
            icm_fixture(repo)
            git(repo,"add",".");git(repo,"commit","-m","fixture")
            base=git(repo,"rev-parse","HEAD");root=d/"trees";rid=str(uuid.uuid4());wa=str(uuid.uuid4());wb=str(uuid.uuid4())
            def tool(w,action,args={}): return execute(repo,root,base,{"run":rid,"worker":w,"action":action,"args":args})
            self.assertFalse(tool(wa,"test")["passed"])
            tool(wa,"write",{"path":"calc.py","text":"def add(a,b): return a+b\n"})
            result=tool(wa,"test"); self.assertTrue(result["passed"],result)
            self.assertFalse(tool(wb,"test")["passed"])
            self.assertIn("a-b",(repo/"calc.py").read_text())
            self.assertIn("a+b",tool(wa,"read",{"path":"calc.py"})["text"])
            with self.assertRaises(ValueError):tool(wa,"write",{"path":"tests/test_calc.py","text":""})
            with self.assertRaises(ValueError):tool(wa,"read",{"path":"../repo/calc.py"})
            self.assertTrue(tool(wa,"diff")["digest"])
            with self.assertRaises(ValueError):tool(wa,"publish",{"digest":"0"*64})
            pub=tool(wa,"publish",{"digest":result["digest"]})
            integrated=tool(wb,"sync",{"dependencies":[{"worker":wa,"commit":pub["commit"]}]})
            self.assertEqual(integrated["integrated"],[pub["commit"]])
            self.assertTrue(tool(wb,"test")["passed"])
            self.assertIn("a-b",(repo/"calc.py").read_text())

if __name__=="__main__":unittest.main()

