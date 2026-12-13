"""Extractive source retrieval: no model, no generated facts, workspace-scoped."""
from datetime import datetime, timezone
import re
import uuid
from urllib.parse import urlparse

STOP = set('many much a an the is are was were be been being do does did can could would should will may might what how who which i we you it its this that these those to of for in on at and or my your our please tell me about from there any some information info details detail actual exactly exact let know need needs required want wondering happen happens take takes allowed allow permitted available play played playing use used using bring brought provide provided wear wearing worn event events tournament tournaments'.split())
ALIASES = {'where': 'place', 'venue': 'place', 'venues': 'place', 'location': 'place', 'locations': 'place', 'address': 'place', 'addresses': 'place', 'located': 'place', 'held': 'place', 'when': 'time', 'time': 'time', 'times': 'time', 'date': 'time', 'dates': 'time', 'day': 'time', 'days': 'time', 'schedule': 'time', 'schedules': 'time', 'start': 'time', 'starts': 'time', 'starting': 'time', 'begin': 'time', 'begins': 'time', 'beginning': 'time', 'opens': 'time', 'open': 'time', 'opening': 'time', 'end': 'time', 'ends': 'time', 'ending': 'time', 'finish': 'time', 'finishes': 'time', 'deadline': 'deadline', 'deadlines': 'deadline', 'due': 'deadline', 'cutoff': 'deadline', 'closing': 'deadline', 'closes': 'deadline', 'close': 'deadline', 'cost': 'fee', 'costs': 'fee', 'price': 'fee', 'prices': 'fee', 'fee': 'fee', 'fees': 'fee', 'payment': 'fee', 'payments': 'fee', 'pay': 'fee', 'charge': 'fee', 'charges': 'fee', 'money': 'fee', 'registration': 'registration', 'register': 'registration', 'registered': 'registration', 'registering': 'registration', 'signup': 'registration', 'enroll': 'registration', 'entry': 'registration', 'player': 'player', 'players': 'player', 'people': 'player', 'person': 'player', 'persons': 'player', 'participant': 'player', 'participants': 'player', 'attendee': 'player', 'attendees': 'player', 'double': 'double', 'doubles': 'double', 'pair': 'double', 'pairs': 'double', 'partner': 'double', 'partners': 'double', 'competitive': 'competitive', 'competition': 'competitive', 'elite': 'competitive', 'advanced': 'competitive', 'footwear': 'footwear', 'shoe': 'footwear', 'shoes': 'footwear', 'sneaker': 'footwear', 'sneakers': 'footwear', 'sole': 'footwear', 'soles': 'footwear', 'racket': 'racket', 'rackets': 'racket', 'racquet': 'racket', 'racquets': 'racket', 'shuttle': 'shuttle', 'shuttles': 'shuttle', 'shuttlecock': 'shuttle', 'shuttlecocks': 'shuttle', 'birdie': 'shuttle', 'birdies': 'shuttle', 'capacity': 'capacity', 'cap': 'capacity', 'capped': 'capacity', 'limit': 'capacity', 'limits': 'capacity', 'limited': 'capacity', 'maximum': 'capacity', 'max': 'capacity', 'compete': 'competitive', 'competes': 'competitive', 'competing': 'competitive'}
FEATURES = [('time', '\\d{1,2}(?::\\d{2})?\\s*(?:a\\.?m\\.?|p\\.?m\\.?)'), ('time', '\\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|march|april|may|june|july|august|september|october|november|december)\\b'), ('place', '\\b(?:road|rd|street|st|avenue|ave|boulevard|blvd|academy|hall|room|lot|gym|center|centre)\\b'), ('fee', '[$£€]\\s*\\d')]

def terms(text):
    value = re.sub(r'sign[ -]+up', 'signup', text.casefold())
    found = set()
    for word in re.findall(r'[a-z]+|[0-9]+', value):
        if word in STOP:
            continue
        found.add(ALIASES.get(word, word[:-1] if len(word) > 4 and word.endswith('s') else word))
    for key, pattern in FEATURES:
        if re.search(pattern, value):
            found.add(key)
    if re.search(r'how many', value) and re.search(r'\b(?:players?|people|participants?|pairs?)\b', value):
        found.add('capacity')
    if re.search(r'how much', value):
        found.add('fee')
    return found


def chunks(text):
    for paragraph in re.split(r'\n\s*\n', text):
        words = paragraph.split()
        current = ''
        for word in words:
            if len(current) + len(word) > 1000 and current:
                yield current
                current = ''
            current = (current + ' ' + word).strip()
        if current:
            yield current


TIME_EVIDENCE = '\\d{1,2}(:\\d{2})?\\s*(a\\.?m\\.?|p\\.?m\\.?)|\\b(monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|march|april|may|june|july|august|september|october|november|december|noon|midnight)\\b'
PLACE_EVIDENCE = '\\b(venue|location|address|road|rd|street|st|avenue|ave|boulevard|blvd|academy|hall|room|lot|gym|center|centre)\\b'

def relevant_passage(workspace, question):
    # Exact approved answers outrank keyword matches and never leave this event.
    key = ' '.join(re.findall(r'\w+', question.casefold()))
    for topic in workspace.get('topics', []):
        if topic.get('answer') and topic.get('key') == key:
            return {'answer': topic['answer'], 'answerKind': 'saved', 'citations': []}
    query = terms(question)
    if not query:
        return None
    matches = []
    for source in workspace.get('sources', []):
        if not source.get('published'):
            continue
        for passage in chunks(source['content']):
            keywords = terms(passage)
            if 'time' in query and not re.search(TIME_EVIDENCE, passage, re.I):
                continue
            if 'place' in query and not re.search(PLACE_EVIDENCE, passage, re.I):
                continue
            if query.issubset(keywords):
                deadline_penalty = int('time' in query and 'deadline' not in query and 'deadline' in keywords)
                matches.append((deadline_penalty, len(keywords), len(passage), source, passage))
    if matches:
        _, _, _, source, passage = min(matches, key=lambda item: item[:3])
        return {'answer': passage, 'answerKind': 'source', 'citations': [{'id': source['id'], 'title': source['title'], 'url': source.get('url', '')}]}
    for topic in workspace.get('topics', []):
        if topic.get('answer') and query == terms(topic['question']):
            return {'answer': topic['answer'], 'answerKind': 'saved', 'citations': []}
    return None


def retry_waiting_questions(workspace):
    for question in workspace.get('questions', []):
        if question.get('answer'):
            continue
        answer = relevant_passage(workspace, question['text'])
        if answer:
            question.update(answer, answeredAt=datetime.now(timezone.utc).isoformat())


def manage_sources(workspace, host, action, payload):
    if not host:
        raise PermissionError('Only event hosts can manage knowledge sources.')
    sources = workspace.setdefault('sources', [])
    if action == 'knowledge_list':
        return {'sources': sources}
    if action == 'knowledge_add':
        title = str(payload.get('title', '')).strip()
        content = str(payload.get('content', '')).strip()
        kind = payload.get('kind')
        url = str(payload.get('url', '')).strip()
        if not 1 <= len(title) <= 200 or not 1 <= len(content) <= 100000 or kind not in {'text', 'link', 'image', 'document'}:
            raise ValueError('Provide a title, supported source type, and up to 100,000 characters of readable text.')
        if url and (urlparse(url).scheme != 'https' or not urlparse(url).hostname):
            raise ValueError('Source links must use HTTPS.')
        if len(sources) >= 60:
            raise ValueError('This event has reached its limit of 60 sources. Remove an old source first.')
        source = {'id': uuid.uuid4().hex, 'title': title, 'content': content, 'kind': kind, 'url': url,
                  'published': False, 'createdAt': datetime.now(timezone.utc).isoformat()}
        sources.append(source)
        return {'source': source}
    source = next((s for s in sources if s['id'] == payload.get('sourceId')), None)
    if not source:
        raise ValueError('Source not found in this workspace.')
    if action == 'knowledge_delete':
        sources.remove(source)
        return {'ok': True}
    if action == 'knowledge_update':
        title = str(payload.get('title', source['title'])).strip()
        content = str(payload.get('content', source['content'])).strip()
        published = payload.get('published', source['published'])
        if not 1 <= len(title) <= 200 or not 1 <= len(content) <= 100000 or not isinstance(published, bool):
            raise ValueError('Provide a title and up to 100,000 characters of readable text.')
        source.update(title=title, content=content, published=published)
        return {'source': source}
    raise ValueError('Unknown knowledge action.')
