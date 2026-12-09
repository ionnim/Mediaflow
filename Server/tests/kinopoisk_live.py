"""Import into synthetic, isolated users. No exported user data or external requests."""
import base64
import csv
import io
import json
import sqlite3
from concurrent.futures import ThreadPoolExecutor

ROUTE = '/Mediaflow/v1/imports/kinopoisk'
REVIEWS = '/Mediaflow/v1/reviews'
HEADER = ['title_ru', 'title_orig', 'year', 'rating', 'date', 'film_url', 'film_id']


def identity(i):
    return str(900000000000000 + i)


def seed(root):
    # 5/6 are two accessible copies. The private movie shares an ID with 7.
    for i, path in enumerate(sorted(root.glob('movies/*/*.nfo')) + list(root.glob('private/*/*.nfo'))):
        if i == 8:  # no Kinopoisk provider ID
            continue
        index = 5 if i == 6 else 7 if i == 16 else i
        entry = f'<uniqueid type="kinopoisk">{identity(index)}</uniqueid>'
        path.write_text(path.read_text().replace('</movie>', entry + '</movie>'))
    path, = root.glob('shows/*/tvshow.nfo')
    path.write_text(path.read_text().replace('</tvshow>', f'<uniqueid type="kinopoisk">{identity(20)}</uniqueid></tvshow>'))


def encoded(rows):
    output = io.StringIO(newline='')
    writer = csv.writer(output)
    writer.writerow(HEADER)
    for i, score, kind in rows:
        writer.writerow(['Synthetic, "title"\nsecond line', '', '', score, '2000-01-01',
                         f'https://www.kinopoisk.ru/{kind}/{identity(i)}/', identity(i)])
    return base64.b64encode(output.getvalue().encode()).decode()


def run(call, admin, viewer, uid, movies, series, allow, data):
    def user_data(item, token=viewer):
        return call('GET', f'/UserItems/{item}/UserData', token)

    def write(item, **values):
        call('POST', f'/UserItems/{item}/UserData', viewer, values)

    def send(rows, mode='watchedAndRatings'):
        return call('POST', ROUTE, viewer, dict(mode=mode, csv=encoded(rows)))

    def films(*ids):
        return [(i, 7, 'film') for i in ids]

    assert 'kinopoiskImport' in call('GET', '/Mediaflow/v1/capabilities', viewer)['features']
    assert call('GET', f'/Items/{movies[0]}?Fields=ProviderIds', viewer)['ProviderIds']['kinopoisk'] == identity(0)
    request = dict(mode='watched', csv=encoded(films(1)))
    call('POST', ROUTE, body=request, expected=401)
    call('POST', '/Auth/Keys?app=import-fixture', admin, expected=204)
    api_key = next(entry['AccessToken'] for entry in call('GET', '/Auth/Keys', admin)['Items']
                   if entry['AppName'] == 'import-fixture')
    call('POST', ROUTE, api_key, request, expected=403)
    other_user = call('GET', '/Users/Me', admin)['Id']
    assert other_user != uid
    call('POST', ROUTE, viewer, {**request, 'userId': other_user}, expected=400)
    call('POST', ROUTE, viewer, {**request, 'destination': 'https://example.invalid'}, expected=400)
    call('POST', ROUTE, viewer, dict(mode='watched', profileId='nickname'), expected=400)
    call('POST', ROUTE, viewer, dict(mode='watched', csv='bm90LWNzdg=='), expected=422)
    assert send([])['rows'] == 0
    before_other = user_data(movies[1], admin)
    episodes = call('GET', '/Items?Recursive=true&IncludeItemTypes=Episode', viewer)['Items']
    episode = episodes[0]['Id']
    episode_before = user_data(episode)
    only = send(films(1) + [(20, 9, 'series')], 'watched')
    assert (only['marked'], only['ratingsAdded'], only['seriesSkipped'], only['errors']) == (1, 0, 1, 0), only
    first = user_data(movies[1])
    assert first['Played'] and first.get('Rating') is None, {k: first.get(k) for k in ('Played', 'Rating', 'PlayCount', 'LastPlayedDate')}
    assert first['PlayCount'] == 0 and not first.get('LastPlayedDate')
    write(movies[2], Rating=8.5, IsFavorite=True)
    write(movies[3], PlaybackPositionTicks=12345678, IsFavorite=True)
    call('PUT', f'{REVIEWS}/items/{movies[4]}', viewer, dict(content='Synthetic review', rating=4.5))
    call('PUT', f'{REVIEWS}/items/{movies[11]}', viewer, dict(content='Synthetic text only'))
    feed = call('GET', f'{REVIEWS}/activity', viewer)
    original_review = call('GET', f'{REVIEWS}/items/{movies[11]}', viewer)
    allow(['movies', 'shows'], ['fixture-parental'])
    rows = films(0, 1, 2, 3, 4, 5, 7, 8, 11) + [(20, 9, 'series'), (20, 5, 'film'), (1, 7, 'film'), (10, 0, 'film')]
    result = send(rows)
    assert (result['unmatched'], result['ambiguous'], result['invalid'], result['duplicates']) == (3, 1, 1, 1), result
    assert (result['marked'], result['ratingsAdded'], result['ratingsPreserved'], result['progressPreserved']) == (4, 5, 2, 1), result
    assert result['seriesSkipped'] == 1 and result['errors'] == 0
    repeat = send(rows)
    assert (repeat['marked'], repeat['ratingsAdded'], repeat['ratingsPreserved']) == (0, 0, 7), repeat
    assert user_data(movies[2])['Rating'] == 8.5 and user_data(movies[2])['IsFavorite']
    assert user_data(movies[3])['PlaybackPositionTicks'] == 12345678 and not user_data(movies[3])['Played']
    assert user_data(movies[1])['Rating'] == 7 and user_data(movies[1])['PlayCount'] == 0
    assert user_data(series[0])['Rating'] == 9 and not user_data(series[0])['Played']
    assert user_data(episode) == episode_before and user_data(movies[1], admin) == before_other
    assert not user_data(movies[4]).get('Rating')  # the existing server review is canonical here
    assert call('GET', f'{REVIEWS}/activity', viewer) == feed
    assert call('GET', f'{REVIEWS}/items/{movies[11]}', viewer) == original_review
    # The same ID becomes ambiguous when the second library is visible.
    allow(['movies', 'shows', 'private']); assert send(films(7))['ambiguous'] == 1
    allow([]); assert send(films(9))['unmatched'] == 1
    allow(['movies', 'shows'])
    # Enhanced can have a personal rating before its background mirror has read the file.
    enhanced = data / 'plugins/configurations/Jellyfin.Plugin.JellyfinEnhanced/reviews.json'
    enhanced.parent.mkdir(exist_ok=True)
    stamp = '2000-01-01T00:00:00Z'
    key = f'{uid}:movie:1009'
    enhanced.write_text(json.dumps({'Reviews': {key: dict(UserId=uid, MediaType='movie', TmdbId='1009', Rating=3,
                                               Content='Synthetic', CreatedAt=stamp, UpdatedAt=stamp)}}))
    outcome = send(films(9)); assert outcome['ratingsPreserved'] == 1 and not user_data(movies[9]).get('Rating'), outcome
    enhanced.write_text('{')
    partial = send(films(12)); assert (partial['marked'], partial['ratingsAdded'], partial['errors']) == (1, 0, 1), partial
    enhanced.unlink()
    retry = send(films(12)); assert (retry['marked'], retry['ratingsAdded'], retry['errors']) == (0, 1, 0)
    with ThreadPoolExecutor(max_workers=2) as pool:
        manual = pool.submit(write, movies[13], Rating=9.5)
        imported = pool.submit(send, films(13))
        manual.result(); imported.result()
    assert user_data(movies[13])['Rating'] == 9.5
    # The fixture proxy refuses every external request, including this synthetic ID.
    call('POST', ROUTE, viewer, dict(mode='watched', profileId=identity(99)), expected=422)
    call('POST', ROUTE, viewer, dict(mode='watched', profileId=identity(99)), expected=429)
    database, = data.glob('**/mediaflow/*/mediaflow.db')
    with sqlite3.connect(database) as db:
        assert db.execute('SELECT COUNT(*) FROM mf_sessions').fetchone()[0] == 0
        assert db.execute('SELECT COUNT(*) FROM mf_events').fetchone()[0] == 0
    needles = [identity(99).encode(), b'Synthetic, ""title""', encoded(films(1)).encode()]
    for path in [*database.parent.glob('mediaflow.db*'), *(data.parent / 'logs').glob('*.log')]:
        contents = path.read_bytes()
        assert not any(secret in contents for secret in needles), 'Source material retained'
    print('Kinopoisk: both modes, rerun, zero playback events, series, resume, limits of visibility, existing/parallel ratings, partial failure and recovery passed.', flush=True)
