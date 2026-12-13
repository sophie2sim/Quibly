"""Extractive source retrieval: no model, no generated facts, workspace-scoped."""
from datetime import datetime, timezone
import re
import uuid
from urllib.parse import urlparse

STOP = set('a an the is are was were be been do does did can could would should what when where why how who which i we you it this that to of for in on at and or my your please tell me about from'.split())

def terms(text):
    return {word.rstrip('s') if len(word) > 4 else word for word in re.findall(r'\w+', text.casefold()) if word not in STOP}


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


def relevant_passage(workspace, question):
    query = terms(question)
    if not query:
        return None
    matches = []
    for source in workspace.get('sources', []):
        if not source.get('published'):
            continue
        for passage in chunks(source['content']):
            if query.issubset(terms(passage)):
                matches.append((len(passage), source, passage))
    if not matches:
        return None
    _, source, passage = min(matches, key=lambda item: item[0])
    return {'answer': passage, 'answerKind': 'source', 'citations': [{'id': source['id'], 'title': source['title'], 'url': source.get('url', '')}]}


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
