import unittest
from workspaces import operate

class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.state = {'workspaces': []}
        self.owner = {'id': 'owner', 'email': 'owner@example.com'}
        self.a = {'id': 'a', 'email': 'a@example.com'}
        self.b = {'id': 'b', 'email': 'b@example.com'}
        self.space = self.call(self.owner, 'create', name='Event')['workspace']

    def call(self, user, action, **payload):
        if hasattr(self, 'space'):
            payload['workspaceId'] = self.space['id']
        return operate(self.state, user, action, payload)

    def join(self, user):
        return self.call(user, 'join', code=self.space['code'].lower())['workspace']

    def ask(self, user, text='Where is the event?'):
        return self.call(user, 'ask', text=text)['workspace']

    def test_permissions_and_private_chat(self):
        with self.assertRaises(PermissionError): self.ask(self.a)
        self.assertEqual(self.call(self.a, 'list')['workspaces'], [])
        self.join(self.a)
        q = self.ask(self.a)['questions'][0]
        with self.assertRaises(PermissionError):
            self.call(self.a, 'answer', questionId=q['id'], answer='Wrong')
        self.join(self.b)
        self.assertEqual(self.call(self.b, 'list')['workspaces'][0]['questions'], [])

    def test_approved_answers_reply_automatically_and_stay_event_scoped(self):
        self.join(self.a)
        q = self.ask(self.a)['questions'][0]
        self.call(self.owner, 'answer', questionId=q['id'], answer='Main hall')
        self.ask(self.a, 'WHERE is the event!!!')
        owner_view = self.call(self.owner, 'list')['workspaces'][0]
        self.assertEqual(owner_view['questions'][-1]['suggestion'], 'Main hall')
        self.assertEqual(owner_view['questions'][-1]['answer'], 'Main hall')
        self.assertEqual(owner_view['questions'][-1]['answerKind'], 'saved')
        self.assertNotIn('suggestion', self.call(self.a, 'list')['workspaces'][0]['questions'][-1])
        second = self.call(self.owner, 'create', name='Other')['workspace']
        isolated = operate(self.state, self.owner, 'ask', {'workspaceId':second['id'], 'text':q['text']})['workspace']
        self.assertEqual(isolated['questions'][0]['suggestion'], '')

    def test_eight_questions_require_multiple_people_and_approved_answer(self):
        self.join(self.a); self.join(self.b)
        q = self.ask(self.a)['questions'][0]
        self.call(self.owner, 'answer', questionId=q['id'], answer='Main hall')
        for _ in range(6): self.ask(self.a)
        self.assertEqual(self.call(self.owner, 'list')['workspaces'][0]['faqs'], [])
        self.assertEqual(self.ask(self.b)['faqs'][0]['count'], 8)

    def test_repeated_single_person_is_not_faq(self):
        self.join(self.a)
        for _ in range(8): result = self.ask(self.a)
        self.assertEqual(result['faqs'], [])
        self.call(self.owner, 'answer', questionId=result['questions'][0]['id'], answer='Main hall')
        self.assertEqual(self.call(self.owner, 'list')['workspaces'][0]['faqs'], [])

    def test_join_idempotent_and_question_validation(self):
        self.join(self.a)
        self.assertEqual(self.join(self.a)['memberCount'], 2)
        for text in ['', '???', 'a'*501]:
            with self.assertRaises(ValueError): self.ask(self.a, text)

    def test_only_owner_can_edit_workspace_and_validation_is_atomic(self):
        self.join(self.a)
        with self.assertRaises(PermissionError):
            self.call(self.a, 'edit', name='Hijacked', description='Wrong')
        with self.assertRaises(ValueError):
            self.call(self.owner, 'edit', name=' ', description='Wrong')
        with self.assertRaises(ValueError):
            self.call(self.owner, 'edit', name='Valid', description='x' * 1001)
        original = self.call(self.owner, 'list')['workspaces'][0]
        self.assertEqual(original['name'], 'Event')
        updated = self.call(self.owner, 'edit', name=' Updated event ', description=' New details ')['workspace']
        self.assertEqual(updated['name'], 'Updated event')
        self.assertEqual(updated['description'], 'New details')
        self.assertEqual(updated['code'], original['code'])
        self.assertEqual(updated['memberCount'], 2)
        self.assertEqual(self.call(self.a, 'list')['workspaces'][0]['name'], 'Updated event')

    def test_cohosts_can_answer_edit_and_share_but_cannot_manage_roles(self):
        self.join(self.a); self.join(self.b)
        question = self.ask(self.b)['questions'][0]
        updated = self.call(self.owner, 'set_cohost', userId='a', isCohost=True)['workspace']
        self.assertEqual(next(m for m in updated['members'] if m['id'] == 'a')['role'], 'cohost')
        host = self.call(self.a, 'list')['workspaces'][0]
        self.assertTrue(host['isHost'])
        self.assertFalse(host['isOwner'])
        self.assertEqual(host['role'], 'cohost')
        self.assertEqual(host['questions'][0]['id'], question['id'])
        self.assertIn('suggestion', host['questions'][0])
        self.call(self.a, 'answer', questionId=question['id'], answer='A host answer')
        self.call(self.a, 'edit', name='Co-host edited event', description='New details')
        with self.assertRaises(PermissionError):
            self.call(self.a, 'set_cohost', userId='b', isCohost=True)
        with self.assertRaises(PermissionError):
            self.call(self.b, 'set_cohost', userId='b', isCohost=True)
        with self.assertRaises(ValueError):
            self.call(self.owner, 'set_cohost', userId='stranger', isCohost=True)
        with self.assertRaises(ValueError):
            self.call(self.owner, 'set_cohost', userId='owner', isCohost=False)
        self.call(self.owner, 'set_cohost', userId='b', isCohost=True)
        self.assertTrue(self.call(self.b, 'list')['workspaces'][0]['isHost'])
        self.call(self.owner, 'set_cohost', userId='a', isCohost=False)
        attendee = self.call(self.a, 'list')['workspaces'][0]
        self.assertFalse(attendee['isHost'])
        self.assertEqual(attendee['questions'], [])
        self.assertEqual(attendee['members'], [])
        with self.assertRaises(PermissionError):
            self.call(self.a, 'answer', questionId=question['id'], answer='No longer a host')
        with self.assertRaises(PermissionError):
            self.call(self.a, 'edit', name='Blocked', description='No')

if __name__ == '__main__': unittest.main()
