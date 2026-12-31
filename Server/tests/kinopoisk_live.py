"""Import into synthetic, isolated users. No exported user data or external requests."""
import base64
import csv
import io
import json
import os
import sqlite3
import subprocess
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlencode
from uuid import UUID

ROUTE = '/Mediaflow/v1/imports/kinopoisk'
REVIEWS = '/Mediaflow/v1/reviews'
HEADER = ['title_ru', 'title_orig', 'year', 'rating', 'date', 'film_url', 'film_id']


def identity(i):
    return str(900000000000000 + i)


def seed(root, ffmpeg, *, statistics_only=False):
    # 5/6 are two accessible copies. The private movie shares an ID with 7.
    for i, path in enumerate(sorted(root.glob('movies/*/*.nfo')) + list(root.glob('private/*/*.nfo'))):
        if i == 8:  # no Kinopoisk provider ID
            path.write_text(path.read_text().replace('</movie>', '<uniqueid type="Imdb">tt9900008</uniqueid></movie>'))
            continue
        index = 5 if i == 6 else 7 if i == 16 else i
        entry = f'<uniqueid type="kinopoisk">{identity(index)}</uniqueid>'
        path.write_text(path.read_text().replace('</movie>', entry + '</movie>'))
    if statistics_only:
        return
    path, = root.glob('shows/*/tvshow.nfo')
    path.write_text(path.read_text().replace('</tvshow>', f'<uniqueid type="kinopoisk">{identity(20)}</uniqueid></tvshow>'))
    unlinked = root / 'shows' / 'Fixture Unlinked Series (2021)'
    season = unlinked / 'Season 01'
    season.mkdir(parents=True)
    episode = season / 'Fixture Unlinked Series S01E01.mp4'
    os.link(root / 'pattern.mp4', episode)
    episode.with_suffix('.nfo').write_text('<episodedetails><title>Fixture Orbit</title><season>1</season><episode>1</episode></episodedetails>')
    (unlinked / 'tvshow.nfo').write_text('<tvshow><title>Fixture Unlinked Series</title><year>2021</year>'
        '<uniqueid type="Tvdb" default="true">790021</uniqueid></tvshow>')
    folder, = root.glob('movies/Fixture 01 *')
    subprocess.run([ffmpeg, '-nostdin', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=blue:s=96x144',
                    '-frames:v', '1', '-threads', '1', str(folder / 'poster.jpg')], check=True)


def encoded(rows):
    output = io.StringIO(newline='')
    writer = csv.writer(output)
    writer.writerow(HEADER)
    for i, score, kind in rows:
        writer.writerow(['Synthetic, "title"\nsecond line', 'Synthetic original', '2022', score, '2000-01-01',
                         f'https://www.kinopoisk.ru/{kind}/{identity(i)}/', identity(i)])
    return base64.b64encode(output.getvalue().encode()).decode()


def run(client, admin, viewer, uid, movies, series, hidden, allow, data, *, statistics_only=False):
    call = client.call

    def user_data(item, token=viewer):
        return call('GET', f'/UserItems/{item}/UserData', token)

    def write(item, **values):
        call('POST', f'/UserItems/{item}/UserData', viewer, values)

    def send(rows, mode='watchedAndRatings'):
        return call('POST', ROUTE, viewer, dict(mode=mode, csv=encoded(rows)))

    def films(*ids):
        return [(i, 7, 'film') for i in ids]

    def history(ids, token=viewer, expected=200):
        return call('POST', f'{ROUTE}/items', token, dict(itemIds=[str(UUID(id)) for id in ids]), expected=expected)

    def applied(report):
        return {UUID(value).hex for value in report['appliedItemIds']}

    assert 'kinopoiskImport' in call('GET', '/Mediaflow/v1/capabilities', viewer)['features']
    ids = call('GET', f'/Items/{movies[0]}?Fields=ProviderIds', viewer)['ProviderIds']
    assert {k.casefold(): v for k, v in ids.items()}['kinopoisk'] == identity(0)
    request = dict(mode='watched', csv=encoded(films(1)))
    call('POST', ROUTE, body=request, expected=401)
    call('POST', '/Auth/Keys?app=import-fixture', admin, expected=204)
    api_key = next(entry['AccessToken'] for entry in call('GET', '/Auth/Keys', admin)['Items']
                   if entry['AppName'] == 'import-fixture')
    call('POST', ROUTE, api_key, request, expected=403)
    history([movies[1]], None, 401)
    history([movies[1]], api_key, 403)
    history([], expected=400)
    history([movies[1]] * 101, expected=400)
    other_user = call('GET', '/Users/Me', admin)['Id']
    assert other_user != uid
    call('POST', ROUTE, viewer, {**request, 'userId': other_user}, expected=400)
    call('POST', ROUTE, viewer, {**request, 'destination': 'https://example.invalid'}, expected=400)
    call('POST', ROUTE, viewer, dict(mode='watched', profileId='nickname'), expected=400)
    call('POST', ROUTE, viewer, dict(mode='watched', csv='bm90LWNzdg=='), expected=422)
    empty = send([])
    assert empty['rows'] == 0 and not applied(empty)
    before_other = user_data(movies[1], admin)
    statistics = '/Mediaflow/v1/statistics'
    def playback():
        page = call('GET', statistics + '/self/history/page?combined=true', viewer)
        board = call('GET', statistics + '/self/leaderboard?period=all&combined=true', viewer)
        return page['totalSessions'], page['activeSeconds'], page.get('historicalSeconds'), page['rewatches'], board['rows']
    original_playback = playback()
    # The release check needs one actual CSV import and its access checks.
    # TV provider matching belongs to the full provider-specific suite.
    if statistics_only:
        only = send(films(1), 'watched')
        assert (only['marked'], only['ratingsAdded'], only['seriesSkipped'], only['errors']) == (1, 0, 0, 0), only
    else:
        primary_series, = (item for item in series if call('GET', f'/Items/{item}?Fields=ProviderIds', viewer)['ProviderIds'].get('Tmdb') == '2000')
        catalog_series, = (item for item in series if call('GET', f'/Items/{item}?Fields=ProviderIds', viewer)['ProviderIds'].get('Tvdb') == '790021')

        episodes = call('GET', f'/Items?ParentId={primary_series}&Recursive=true&IncludeItemTypes=Episode', viewer)['Items']
        episode = episodes[0]['Id']
        episode_before = user_data(episode)
        only = send(films(1) + [(20, 9, 'series')], 'watched')
        assert (only['marked'], only['ratingsAdded'], only['seriesSkipped'], only['errors']) == (1, 0, 1, 0), only
    assert applied(only) == {movies[1]}
    first = user_data(movies[1])
    assert first['Played'] and first.get('Rating') is None, {k: first.get(k) for k in ('Played', 'Rating', 'PlayCount', 'LastPlayedDate')}
    assert first['PlayCount'] == 0 and not first.get('LastPlayedDate')
    assert playback() == original_playback
    print("Kinopoisk import changed catalog flags only. History, time, repeats and leaderboard unchanged.", flush=True)
    if statistics_only:
        assert user_data(movies[1], admin) == before_other
        assert not call('GET', statistics + '/admin/history/page', admin)['rows']
        return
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
    changed = {movies[i] for i in (1, 2, 3, 4, 7, 11)} | {primary_series}
    assert applied(result) == changed and len(result['appliedItemIds']) == len(changed)
    cards = {UUID(item['Id']).hex: item for item in history([*changed, hidden, movies[0], episode])}
    assert set(cards) == changed, cards.keys()
    assert cards[movies[1]]['Type'] == 'Movie' and cards[movies[1]]['UserData']['Played']
    poster_tag = cards[movies[1]]['ImageTags']['Primary']
    assert poster_tag
    poster_url = f"/Items/{movies[1]}/Images/Primary?{urlencode(dict(tag=poster_tag, maxWidth=240))}"
    connection, poster = client.request('GET', poster_url, viewer)
    try:
        assert poster.status == 200 and poster.getheader('Content-Type', '').startswith('image/') and poster.read()
    finally:
        connection.close()
    assert cards[movies[1]]['UserData']['Rating'] == 7
    assert cards[primary_series]['Type'] == 'Series' and cards[primary_series]['UserData']['Rating'] == 9
    assert not history([movies[1]], admin)[0].get('UserData', {}).get('Rating')
    repeat = send(rows)
    assert (repeat['marked'], repeat['ratingsAdded'], repeat['ratingsPreserved']) == (0, 0, 7), repeat
    assert not applied(repeat)
    assert user_data(movies[2])['Rating'] == 8.5 and user_data(movies[2])['IsFavorite']
    assert user_data(movies[3])['PlaybackPositionTicks'] == 12345678 and not user_data(movies[3])['Played']
    assert user_data(movies[1])['Rating'] == 7 and user_data(movies[1])['PlayCount'] == 0
    assert user_data(primary_series)['Rating'] == 9 and not user_data(primary_series)['Played']
    assert user_data(episode) == episode_before and user_data(movies[1], admin) == before_other
    assert not user_data(movies[4]).get('Rating')  # the existing server review is canonical here
    assert call('GET', f'{REVIEWS}/activity', viewer) == feed
    assert call('GET', f'{REVIEWS}/items/{movies[11]}', viewer) == original_review
    # The same ID becomes ambiguous when the second library is visible.
    allow(['movies', 'shows', 'private']); assert send(films(7))['ambiguous'] == 1
    allow([])
    assert send(films(9))['unmatched'] == 1
    assert not history([movies[1]])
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
    assert applied(partial) == {movies[12]}
    enhanced.unlink()
    retry = send(films(12)); assert (retry['marked'], retry['ratingsAdded'], retry['errors']) == (0, 1, 0)
    assert applied(retry) == {movies[12]}
    with ThreadPoolExecutor(max_workers=2) as pool:
        manual = pool.submit(write, movies[13], Rating=9.5)
        imported = pool.submit(send, films(13))
        manual.result(); imported.result()
    assert user_data(movies[13])['Rating'] == 9.5

    def preview(rows, mode='watchedAndRatings'):
        return call('POST', f'{ROUTE}/preview', viewer, dict(mode=mode, csv=encoded(rows)))

    def apply(plan, token=viewer, expected=200, **options):
        return call('POST', f'{ROUTE}/apply', token, dict(previewId=plan['id'], **options), expected=expected)

    def undo(report, token=viewer, expected=200):
        return call('POST', f'{ROUTE}/undo', token, dict(receiptId=report['undo']['id']), expected=expected)

    def key(i):
        return f'film/{identity(i)}'

    def catalog(plan, source_key, tmdb, *, token=viewer, expected=200, **ids):
        body = dict(key=source_key, tmdbId=tmdb, series=source_key.startswith('series/')) | ids
        return call('POST', f"{ROUTE}/preview/{plan['id']}/catalog", token, body, expected=expected)

    assert 'kinopoiskPreview' in call('GET', '/Mediaflow/v1/capabilities', viewer)['features']
    call('POST', f'{ROUTE}/preview', api_key, request, expected=403)
    before14 = user_data(movies[14])
    ratings = preview(films(14), 'ratings')
    candidate, = ratings['titles'][0]['candidates']
    assert candidate['rate'] and not candidate['mark'] and candidate['year'] == 2020, candidate
    assert ratings['titles'][0]['title'] == 'Synthetic, "title" second line' and ratings['titles'][0]['year'] == 2022
    assert user_data(movies[14]) == before14
    apply(ratings, admin, expected=410)
    rating_result = apply(ratings)
    assert (rating_result['marked'], rating_result['ratingsAdded']) == (0, 1)
    assert not user_data(movies[14])['Played'] and user_data(movies[14])['Rating'] == 7
    assert apply(ratings) == rating_result  # Lost response and retry never apply the same preview twice.
    previous = base64.b64decode(rating_result['undo']['previous'])
    assert len(previous) == 17 and UUID(bytes=previous[:16]).hex == movies[14] and previous[-1] == 2
    undo(rating_result, admin, expected=410)
    ratings_undone = undo(rating_result)
    assert ratings_undone['ratingsRemoved'] == 1 and ratings_undone['unmarked'] == 0
    assert undo(rating_result) == ratings_undone
    restored14 = user_data(movies[14])
    # Jellyfin 10.11 chooses a different internal key for an empty row once it has been materialized.
    assert {k: v for k, v in restored14.items() if k != 'Key'} == {k: v for k, v in before14.items() if k != 'Key'}, (restored14, before14)

    discarded = preview(films(14))
    call('DELETE', f"{ROUTE}/preview/{discarded['id']}", viewer, expected=204)
    apply(discarded, expected=410)

    # A formerly ambiguous title still requires the viewer's choice if a copy disappears.
    allow(['movies', 'shows', 'private'])
    write(movies[7], Played=False, Rating=7)
    duplicate = preview(films(7), 'watched')
    assert duplicate['titles'][0]['matchNote'] == 'ambiguous'
    allow(['movies', 'shows'])
    unchanged = apply(duplicate)
    assert unchanged['issues'] == {key(7): 'ambiguous'} and not applied(unchanged)
    assert not user_data(movies[7])['Played']

    before = {i: user_data(movies[i]) for i in [5, 6, 10, 14, 15]}
    plan = preview(films(5, 8, 10, 14, 15))
    titles = {title['key']: title for title in plan['titles']}
    copies = titles[key(5)]['candidates']
    assert titles[key(5)]['matchNote'] == 'ambiguous' and {UUID(c['itemId']).hex for c in copies} == {movies[5], movies[6]}
    assert all(c['libraries'] and c['name'] and c['tmdbId'] for c in copies)
    assert titles[key(8)]['matchNote'] == 'unmatched' and not titles[key(8)]['candidates']
    assert all(user_data(movies[i]) == data_before for i, data_before in before.items())
    apply(plan, expected=400, choices={key(5): str(UUID(movies[10]))})
    apply(plan, expected=400, excluded=[key(101)])
    write(movies[15], Rating=9.5)
    result = apply(plan, choices={key(5): str(UUID(movies[6]))}, excluded=[key(10)])
    assert (result['marked'], result['ratingsAdded'], result['ratingsPreserved'], result['excluded'], result['previewChanged']) == (3, 2, 1, 1, 1), result
    assert result['issues'] == {key(8): 'unmatched'} and applied(result) == {movies[i] for i in [6, 14, 15]}
    assert user_data(movies[5]) == before[5] and user_data(movies[10]) == before[10]
    undo(rating_result, expected=410)  # Only the last transfer which wrote data remains available.
    write(movies[6], Played=False)
    write(movies[6], Played=True)  # A newer edit counts even if the current value looks the same.
    write(movies[14], Rating=8.5, IsFavorite=True)
    reverted = undo(result)
    assert (reverted['unmarked'], reverted['ratingsRemoved'], reverted['preserved'], reverted['errors']) == (2, 1, 2, 0), reverted
    assert {UUID(item).hex for item in reverted['restoredItemIds']} == {movies[15]}
    assert user_data(movies[6])['Played'] and user_data(movies[6]).get('Rating') is None
    assert not user_data(movies[14])['Played'] and user_data(movies[14])['Rating'] == 8.5 and user_data(movies[14])['IsFavorite']
    assert not user_data(movies[15])['Played'] and user_data(movies[15])['Rating'] == 9.5
    assert undo(result) == reverted

    assert 'kinopoiskCatalogMatch' in call('GET', '/Mediaflow/v1/capabilities', viewer)['features']
    tv_key = f'series/{identity(21)}'
    catalog_episodes = (episode['Id'] for episode in call('GET', '/Items?Recursive=true&IncludeItemTypes=Episode', viewer)['Items']
                        if episode.get('SeriesId', '').replace('-', '') == catalog_series)
    before_movie = user_data(movies[8])
    before_tv = user_data(catalog_series)
    catalog_episode_data = {episode: user_data(episode) for episode in catalog_episodes}
    before_other = user_data(movies[8], admin)
    missed = preview(films(8, 88) + [(21, 9, 'series')])
    assert missed['catalogMatching'] and all(title['matchNote'] == 'unmatched' for title in missed['titles']), missed
    apply(missed, expected=400, choices={key(8): str(UUID(movies[8]))})
    catalog(missed, key(8), 1008, token=api_key, expected=403)
    catalog(missed, key(8), 1008, token=admin, expected=410)
    catalog(missed, key(8), 1008, series=True, expected=400)
    assert catalog(missed, key(8), 1010) == []  # the item already carries a different Kinopoisk ID
    assert catalog(missed, key(8), 1009, imdbId='tt9900008') == []  # conflicting provider IDs
    allows_movies = ['movies', 'shows']
    allow(['shows'])
    assert catalog(missed, key(8), 1008) == []
    allow(allows_movies)
    movie, = catalog(missed, key(8), 1008, imdbId='tt9900008')
    show, = catalog(missed, tv_key, 790099, tvdbId=790021)
    assert UUID(movie['itemId']).hex == movies[8] and movie['mark'] and movie['rate'] and movie['libraries']
    assert UUID(show['itemId']).hex == catalog_series and not show['mark'] and show['rate'] and show['watchNote'] in ('series', 'alreadyPlayed'), show
    assert user_data(movies[8]) == before_movie and user_data(catalog_series) == before_tv
    assert catalog(missed, key(88), 1008)[0]['itemId'] == movie['itemId']
    apply(missed, expected=400, choices={key(8): movie['itemId'], key(88): movie['itemId']})
    recovered = apply(missed, choices={key(8): movie['itemId'], tv_key: show['itemId']})
    assert (recovered['catalogMatched'], recovered['marked'], recovered['ratingsAdded'], recovered['unmatched']) == (2, 1, 2, 1), recovered
    assert user_data(movies[8])['Rating'] == 7 and user_data(movies[8])['Played']
    assert user_data(catalog_series)['Rating'] == 9 and user_data(catalog_series)['Played'] == before_tv['Played']
    assert all(user_data(episode) == state for episode, state in catalog_episode_data.items())
    assert user_data(movies[8], admin) == before_other and apply(missed) == recovered
    catalog(missed, key(8), 1008, expected=410)
    again = preview(films(8))
    retained, = catalog(again, key(8), 1008)
    assert not retained['mark'] and not retained['rate'] and retained['ratingNote'] == 'existing', retained
    same = apply(again, choices={key(8): retained['itemId']})
    assert same['ratingsAdded'] == 0 and same['ratingsPreserved'] == 1 and same['marked'] == 0
    discarded = undo(recovered)
    assert discarded['ratingsRemoved'] == 2 and discarded['unmarked'] == 1 and discarded['errors'] == 0

    lost_access = preview(films(8))
    authorized, = catalog(lost_access, key(8), 1008)
    allow(['shows'])
    inaccessible = apply(lost_access, choices={key(8): authorized['itemId']})
    assert inaccessible['unmatched'] == 1 and inaccessible['catalogMatched'] == 0 and not applied(inaccessible)
    allow(allows_movies)
    assert user_data(movies[8]).get('Rating') is None and not user_data(movies[8])['Played']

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
    print('Kinopoisk: preview, Seerr provider-ID matching, permission changes, single selection, retry, undo, and zero playback events passed.', flush=True)
