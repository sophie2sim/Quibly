import unittest
from workspaces import operate

class KnowledgeTests(unittest.TestCase):
    def setUp(self):
        self.state={'workspaces':[]}
        self.owner={'id':'owner','email':'owner@example.com'}
        self.member={'id':'member','email':'member@example.com'}
        self.workspace=operate(self.state,self.owner,'create',{'name':'Event'})['workspace']
        operate(self.state,self.member,'join',{'code':self.workspace['code']})

    def call(self,action,user=None,**data):
        return operate(self.state,user or self.owner,action,{'workspaceId':self.workspace['id'],**data})

    def add(self,content='Parking is in lot B. Registration opens at 9 AM.',kind='text'):
        return self.call('knowledge_add',title='Event guide',content=content,kind=kind,url='')['source']

    def test_drafts_are_not_used_and_published_passages_are_cited(self):
        source=self.add()
        before=self.call('ask',self.member,text='Where is parking?')['workspace']['questions'][-1]
        self.assertEqual(before['answer'],'')
        self.call('knowledge_update',sourceId=source['id'],published=True)
        answer=self.call('ask',self.member,text='Where is parking?')['workspace']['questions'][-1]
        self.assertIn('lot B',answer['answer'])
        self.assertEqual(answer['answerKind'],'source')
        self.assertEqual(answer['citations'][0]['title'],'Event guide')
        self.assertIsNotNone(answer['answeredAt'])

    def test_members_cannot_read_or_modify_source_documents(self):
        source=self.add()
        for action,payload in [('knowledge_list',{}),('knowledge_add',{'title':'X','content':'X','kind':'text'}),
            ('knowledge_update',{'sourceId':source['id'],'published':True}),('knowledge_delete',{'sourceId':source['id']})]:
            with self.assertRaises(PermissionError):self.call(action,self.member,**payload)
        view=self.call('list',self.member)['workspaces'][0]
        self.assertNotIn('sources',view)

    def test_other_workspaces_and_unknown_questions_never_receive_source_answers(self):
        source=self.add();self.call('knowledge_update',sourceId=source['id'],published=True)
        unknown=self.call('ask',self.member,text='Is vegetarian lunch available?')['workspace']['questions'][-1]
        self.assertEqual(unknown['answer'],'')
        other=operate(self.state,self.owner,'create',{'name':'Other event'})['workspace']
        operate(self.state,self.member,'join',{'code':other['code']})
        other_answer=operate(self.state,self.member,'ask',{'workspaceId':other['id'],'text':'Where is parking?'})['workspace']['questions'][-1]
        self.assertEqual(other_answer['answer'],'')
        with self.assertRaises(ValueError):operate(self.state,self.owner,'knowledge_delete',{'workspaceId':other['id'],'sourceId':source['id']})

    def test_unpublish_delete_and_edit_affect_future_answers(self):
        source=self.add();self.call('knowledge_update',sourceId=source['id'],published=True)
        old=self.call('ask',self.member,text='Where is parking?')['workspace']['questions'][-1]
        self.call('knowledge_update',sourceId=source['id'],content='Parking is now in lot C.',published=True)
        updated=self.call('ask',self.member,text='Where is parking?')['workspace']['questions'][-1]
        self.assertIn('lot C',updated['answer'])
        self.call('knowledge_update',sourceId=source['id'],published=False)
        self.assertEqual(self.call('ask',self.member,text='Where is parking?')['workspace']['questions'][-1]['answer'],'')
        self.call('knowledge_delete',sourceId=source['id'])
        view=self.call('list',self.member)['workspaces'][0]
        self.assertIn('lot B',next(q for q in view['questions'] if q['id']==old['id'])['answer'])
        self.assertEqual(view['knowledgeCount'],0)

    def test_cohost_access_and_revocation(self):
        self.call('set_cohost',userId='member',isCohost=True)
        source=self.call('knowledge_add',self.member,title='Guide',content='Parking is in lot B.',kind='text')['source']
        self.assertEqual(len(self.call('knowledge_list',self.member)['sources']),1)
        self.call('set_cohost',userId='member',isCohost=False)
        with self.assertRaises(PermissionError):self.call('knowledge_update',self.member,sourceId=source['id'],published=True)

    def test_validation_and_host_override(self):
        for data in [{'title':'','content':'text','kind':'text'}, {'title':'x','content':'a'*100001,'kind':'text'},
            {'title':'x','content':'text','kind':'other'},{'title':'x','content':'text','kind':'link','url':'javascript:alert(1)'}]:
            with self.assertRaises(ValueError):self.call('knowledge_add',**data)
        source=self.add();self.call('knowledge_update',sourceId=source['id'],published=True)
        q=self.call('ask',self.member,text='Where is parking?')['workspace']['questions'][-1]
        updated=self.call('answer',questionId=q['id'],answer='Please use lot D instead.')['workspace']['questions'][-1]
        self.assertEqual(updated['answerKind'],'host')
        self.assertEqual(updated['citations'],[])

    def test_natural_question_phrasing_matches_event_facts(self):
        source=self.add(content="""Saturday, December 12, 2026. 9 AM–1 PM Pacific.

Location: US Badminton Academy, 4569 Las Positas Rd, Livermore.

Competitive Doubles is capped at 32 players (16 pairs).

Bring your own rackets and warm-up shuttlecocks.

Only white non-marking footwear is permitted. Black-soled shoes are prohibited.

Registration deadline: December 9, 2026 at 11:59 PM Pacific.""")
        self.call('knowledge_update',sourceId=source['id'],published=True)
        for question,expected in [('What time does the tournament start?','9 AM'),('Where is the venue?','4569'),
            ('How many players can compete in doubles?','32'),('Do I need to bring a racket?','rackets'),
            ('Can I wear black shoes?','prohibited'),('When does sign-up close?','December 9')]:
            with self.subTest(question=question):
                result=self.call('ask',self.member,text=question)['workspace']['questions'][-1]
                self.assertIn(expected,result['answer'])
                self.assertEqual(result['answerKind'],'source')
        for question in ['How much does registration cost?','Is lunch free?','What is the refund policy?']:
            with self.subTest(question=question):
                result=self.call('ask',self.member,text=question)['workspace']['questions'][-1]
                self.assertEqual(result['answer'],'')

    def test_publishing_resolves_waiting_questions_but_not_unknown_questions(self):
        waiting=self.call('ask',self.member,text='What time does it start?')['workspace']['questions'][-1]
        unknown=self.call('ask',self.member,text='What is the refund policy?')['workspace']['questions'][-1]
        source=self.add(content='The event schedule is 9 AM to 1 PM.')
        self.call('knowledge_update',sourceId=source['id'],published=True)
        questions=self.call('list',self.member)['workspaces'][0]['questions']
        self.assertIn('9 AM',next(q for q in questions if q['id']==waiting['id'])['answer'])
        self.assertEqual(next(q for q in questions if q['id']==unknown['id'])['answer'],'')

    def test_approved_answers_are_reused_and_resolve_waiting_repeats(self):
        first=self.call('ask',self.member,text='Where is the event?')['workspace']['questions'][-1]
        repeat=self.call('ask',self.member,text='Where is the event?')['workspace']['questions'][-1]
        self.call('answer',questionId=first['id'],answer='The Main Hall.')
        questions=self.call('list',self.member)['workspaces'][0]['questions']
        self.assertEqual(next(q for q in questions if q['id']==repeat['id'])['answer'],'The Main Hall.')
        automatic=self.call('ask',self.member,text='Where is the venue?')['workspace']['questions'][-1]
        self.assertEqual(automatic['answer'],'The Main Hall.')
        self.assertEqual(automatic['answerKind'],'saved')

if __name__=='__main__':unittest.main()
