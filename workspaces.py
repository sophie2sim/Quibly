"""Event-scoped questions and owner-approved answers for the local API."""
import re
import secrets
import uuid
from knowledge import manage_sources, relevant_passage, retry_waiting_questions
from datetime import datetime, timezone

FAQ_THRESHOLD = 8


def normalized(text):
    return ' '.join(re.findall(r'\w+', text.casefold()))


def is_host(workspace, user_id):
    return workspace['ownerId'] == user_id or user_id in workspace.get('cohosts', [])


def public_workspace(workspace, user_id):
    owner = workspace['ownerId'] == user_id
    host = is_host(workspace, user_id)
    result = {key: value for key, value in workspace.items() if key not in {'members', 'topics', 'questions', 'cohosts', 'memberEmails', 'sources'}}
    result['isOwner'] = owner
    result['isHost'] = host
    result['role'] = 'owner' if owner else 'cohost' if host else 'member'
    result['members'] = [{'id': member, 'email': workspace.get('memberEmails', {}).get(member, member),
                          'role': 'owner' if member == workspace['ownerId'] else 'cohost' if is_host(workspace, member) else 'member'}
                         for member in workspace['members']] if owner else []
    result['knowledgeCount'] = sum(bool(source.get('published')) for source in workspace.get('sources', []))
    result['memberCount'] = len(workspace['members'])
    topics = {topic['id']: topic for topic in workspace['topics']}
    result['faqs'] = [dict(topic, count=sum(q['topicId'] == topic['id'] for q in workspace['questions']))
                      for topic in workspace['topics'] if topic.get('answer')
                      and sum(q['topicId'] == topic['id'] for q in workspace['questions']) >= FAQ_THRESHOLD
                      and len({q['userId'] for q in workspace['questions'] if q['topicId'] == topic['id']}) >= 2]
    result['questions'] = []
    for question in workspace['questions']:
        if not host and question['userId'] != user_id:
            continue
        item = dict(question)
        item.pop('userId', None)
        if host:
            item['suggestion'] = topics[question['topicId']].get('answer', '')
        result['questions'].append(item)
    return result


def operate(state, user, action, payload):
    """Mutates state under the caller's lock; validates membership on every request."""
    spaces = state['workspaces']
    user_id = user['id']
    if action == 'list':
        return {'workspaces': [public_workspace(w, user_id) for w in spaces if user_id in w['members']]}
    if action == 'create':
        name = str(payload.get('name', '')).strip()
        description = str(payload.get('description', '')).strip()
        if not name or len(name) > 100 or len(description) > 1000:
            raise ValueError('Enter an event name (up to 100 characters) and description (up to 1000).')
        code = secrets.token_hex(5).upper()
        while any(w['code'] == code for w in spaces):
            code = secrets.token_hex(5).upper()
        workspace = {'id': uuid.uuid4().hex, 'name': name, 'description': description, 'code': code,
                     'ownerId': user_id, 'members': [user_id], 'cohosts': [], 'memberEmails': {user_id: user['email']}, 'topics': [], 'questions': []}
        spaces.append(workspace)
        return {'workspace': public_workspace(workspace, user_id)}
    if action == 'join':
        code = str(payload.get('code', '')).strip().upper()
        workspace = next((w for w in spaces if w['code'] == code), None)
        if not workspace:
            raise ValueError('No event found with that invite code.')
        workspace.setdefault('memberEmails', {})[user_id] = user['email']
        if user_id not in workspace['members']:
            workspace['members'].append(user_id)
        return {'workspace': public_workspace(workspace, user_id)}
    workspace = next((w for w in spaces if w['id'] == payload.get('workspaceId') and user_id in w['members']), None)
    if not workspace:
        raise PermissionError('Workspace unavailable. Join with an invite code first.')
    if action.startswith('knowledge_'):
        result = manage_sources(workspace, is_host(workspace, user_id), action, payload)
        if action == 'knowledge_update' and result.get('source', {}).get('published'):
            retry_waiting_questions(workspace)
        return result
    if action == 'set_cohost':
        if workspace['ownerId'] != user_id:
            raise PermissionError('Only the creator can manage co-hosts.')
        target = payload.get('userId')
        enabled = payload.get('isCohost')
        if target not in workspace['members'] or target == workspace['ownerId'] or not isinstance(enabled, bool):
            raise ValueError('Choose another workspace member and a valid co-host role.')
        cohosts = workspace.setdefault('cohosts', [])
        if enabled and target not in cohosts:
            cohosts.append(target)
        elif not enabled and target in cohosts:
            cohosts.remove(target)
    elif action == 'edit':
        if not is_host(workspace, user_id):
            raise PermissionError('Only hosts can edit this workspace.')
        name = str(payload.get('name', '')).strip()
        description = str(payload.get('description', '')).strip()
        if not name or len(name) > 100 or len(description) > 1000:
            raise ValueError('Enter an event name (up to 100 characters) and description (up to 1000).')
        workspace['name'] = name
        workspace['description'] = description
    elif action == 'ask':
        text = str(payload.get('text', '')).strip()
        if not text or len(text) > 500:
            raise ValueError('Enter a question of up to 500 characters.')
        key = normalized(text)
        if not key:
            raise ValueError('Please include words in your question.')
        topic = next((t for t in workspace['topics'] if t['key'] == key), None)
        if not topic:
            topic = {'id': uuid.uuid4().hex, 'key': key, 'question': text, 'answer': ''}
            workspace['topics'].append(topic)
        workspace['questions'].append({'id': uuid.uuid4().hex, 'topicId': topic['id'], 'text': text,
            'userId': user_id, 'author': user['email'], 'createdAt': datetime.now(timezone.utc).isoformat(),
            'answer': '', 'answeredAt': None, 'answerKind': 'host', 'citations': []})
        automatic = relevant_passage(workspace, text)
        if automatic:
            workspace['questions'][-1].update(automatic, answeredAt=datetime.now(timezone.utc).isoformat())
    elif action == 'answer':
        if not is_host(workspace, user_id):
            raise PermissionError('Only hosts can approve answers.')
        question = next((q for q in workspace['questions'] if q['id'] == payload.get('questionId')), None)
        if not question:
            raise ValueError('Question not found.')
        answer = str(payload.get('answer', '')).strip()
        if not answer or len(answer) > 5000:
            raise ValueError('Enter an answer of up to 5000 characters.')
        question['answer'] = answer
        question['answerKind'] = 'host'
        question['citations'] = []
        question['answeredAt'] = datetime.now(timezone.utc).isoformat()
        next(t for t in workspace['topics'] if t['id'] == question['topicId'])['answer'] = answer
        retry_waiting_questions(workspace)
    else:
        raise ValueError('Unknown workspace action.')
    return {'workspace': public_workspace(workspace, user_id)}
