import unittest
from prepare_training import label_rows,group_splits

class PreparationTests(unittest.TestCase):
    def test_coarse_is_weak_and_has_no_end(self):
        rows=[{'start_seconds':s,'end_seconds':None,'text':'text'} for s in (0,15,29)]
        result=label_rows(rows,[[0,30]])
        self.assertEqual([r['label'] for r in result],['unknown','weak_sponsor','unknown'])
        self.assertTrue(all(r['end_seconds'] is None for r in result))
        self.assertFalse(any(r['supervised_negative'] for r in result))

    def test_exact_boundary_crossing_is_unknown(self):
        rows=[{'start_seconds':s,'end_seconds':e,'text':'text'} for s,e in [(0,5),(8,15),(20,30)]]
        self.assertEqual([r['label'] for r in label_rows(rows,[[0,10]])],['sponsor','unknown','unknown'])

    def episode(self,vid,show,text):
        return {'video_id':vid,'shows':[{'playlist':show}],'channel_id':None,
                'segments':[{'segment':[0,60]}],'rows':[{'start_seconds':0,'text':text}]}

    def test_related_shows_and_duplicate_scripts_do_not_leak(self):
        script=' '.join('word'+str(i) for i in range(30))
        a=self.episode('a','show1',script)
        b=self.episode('b','show2',script+' extra')
        c=self.episode('c','show2','different')
        groups=group_splits([a,b,c])
        self.assertEqual(groups['a'],groups['b']);self.assertEqual(groups['b'],groups['c'])
        self.assertEqual(groups,group_splits([c,b,a]))

if __name__=='__main__':unittest.main()
