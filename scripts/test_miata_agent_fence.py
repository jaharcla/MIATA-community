import pathlib,tempfile,time,unittest,uuid,sqlite3
from unittest.mock import patch
from miata_agent_workspace import execute_fenced

class FenceTests(unittest.TestCase):
    def test_dedup_and_stale_fence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=pathlib.Path(tmp)/"state";repo=pathlib.Path(tmp)/"repo";repo.mkdir()
            run,worker,op=(str(uuid.uuid4()) for _ in range(3))
            data={"run":run,"worker":worker,"operationID":op,"fence":1,"goalRevision":1,"expires":time.time()+60,"action":"write","args":{"path":"a.py","text":"fixture"}}
            with patch("miata_agent_workspace.execute",return_value={"written":"a.py"}) as execute:
                first=execute_fenced(repo,root,"a"*40,data)
                self.assertEqual(execute_fenced(repo,root,"a"*40,data),first)
                self.assertEqual(execute.call_count,1)
                with self.assertRaisesRegex(ValueError,"identity conflict"):
                    execute_fenced(repo,root,"a"*40,dict(data,args={"different":True}))
                with self.assertRaisesRegex(ValueError,"Stale fence"):
                    execute_fenced(repo,root,"a"*40,dict(data,operationID=str(uuid.uuid4())))
                with self.assertRaisesRegex(ValueError,"Lease expired"):
                    execute_fenced(repo,root,"a"*40,dict(data,operationID=str(uuid.uuid4()),fence=2,expires=time.time()-1))
                self.assertEqual(execute.call_count,1)
    def test_uncertain_effect_blocks_new_dispatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=pathlib.Path(tmp)/"state";repo=pathlib.Path(tmp)/"repo";repo.mkdir()
            data={"run":str(uuid.uuid4()),"worker":str(uuid.uuid4()),"operationID":str(uuid.uuid4()),"fence":1,"goalRevision":1,
                  "expires":time.time()+60,"action":"write","args":{}}
            with patch("miata_agent_workspace.execute",side_effect=TimeoutError()) as execute:
                with self.assertRaises(TimeoutError):execute_fenced(repo,root,"a"*40,data)
                with self.assertRaisesRegex(ValueError,"Uncertain"):
                    execute_fenced(repo,root,"a"*40,data)
                with self.assertRaisesRegex(ValueError,"Uncertain"):
                    execute_fenced(repo,root,"a"*40,dict(data,operationID=str(uuid.uuid4()),fence=2))
                self.assertEqual(execute.call_count,1)
            with sqlite3.connect(root/"execution.sqlite3") as db:
                self.assertEqual(db.execute("SELECT state FROM operations").fetchall(),[("uncertain",)])
if __name__=="__main__":unittest.main()
