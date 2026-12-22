module Tests exposing (..)

import Dict
import Expect
import Html.Attributes as A
import Http
import Json.Decode as D
import Json.Encode as E
import Main
import Set
import Test exposing (..)
import Test.Html.Query as Query
import Test.Html.Selector as Sel
import Url
import Xml.Decode as X



-- Helpers


exampleUrl : Url.Url
exampleUrl =
    case Url.fromString "https://example.com/feed.xml" of
        Just u ->
            u

        Nothing ->
            Debug.todo "exampleUrl: unreachable"


thumbUrl : Url.Url
thumbUrl =
    case Url.fromString "https://example.com/thumb.jpg" of
        Just u ->
            u

        Nothing ->
            Debug.todo "thumbUrl: unreachable"


sampleChannel : Main.Channel
sampleChannel =
    { title = "Sample Channel"
    , description = "A sample"
    , thumb = Just thumbUrl
    , rss = exampleUrl
    , author = Just "Author"
    , episodeCount = Just 10
    , categories = Just [ "Tech" ]
    }


sampleEpisode : String -> Main.Episode
sampleEpisode id =
    { id = id
    , title = "Episode " ++ id
    , thumb = Just thumbUrl
    , coverArt = Nothing
    , src = exampleUrl
    , index = 0
    , durationSeconds = Just 600
    , publishedAt = Just "2024-01-01T00:00:00Z"
    , season = Just 1
    , episodeNum = Just 1
    , channelTitle = Just "Sample Channel"
    , isShort = False
    , live = Nothing
    }


sampleLibrary : Main.Library
sampleLibrary =
    { channels = Dict.fromList [ ( "https://example.com/feed.xml", sampleChannel ) ]
    , episodes = Dict.fromList [ ( "https://example.com/feed.xml", Dict.fromList [ ( "ep1", sampleEpisode "ep1" ), ( "ep2", sampleEpisode "ep2" ) ] ) ]
    , queue = Dict.fromList [ ( "ep3", sampleEpisode "ep3" ) ]
    , watched = Set.fromList [ "ep-watched" ]
    , watchHistory = []
    , discover = []
    , discoverAt = Nothing
    }


emptyLibrary : Main.Library
emptyLibrary =
    { channels = Dict.empty
    , episodes = Dict.empty
    , queue = Dict.empty
    , watched = Set.empty
    , watchHistory = []
    , discover = []
    , discoverAt = Nothing
    }


sampleFeed : Main.Feed
sampleFeed =
    let
        ep2 =
            sampleEpisode "feed-ep-2"
    in
    { channel = sampleChannel
    , episodes =
        Dict.fromList
            [ ( "feed-ep-1", sampleEpisode "feed-ep-1" )
            , ( "feed-ep-2", { ep2 | index = 1 } )
            ]
    }


loadedLib : Result String Main.Library
loadedLib =
    Ok sampleLibrary


loadedFeed : Main.Loadable Main.Feed
loadedFeed =
    Main.Loadable (Just (Ok sampleFeed))



-- ============================================================
-- Library codecs
-- ============================================================


libraryCodecs : Test
libraryCodecs =
    describe "Library codecs"
        [ test "libraryEncoder → libraryDecoder round-trips a library with history, discover, and a live episode" <|
            \_ ->
                let
                    ep =
                        sampleEpisode "live"

                    lib =
                        { sampleLibrary
                            | queue = Dict.insert "live" { ep | live = Just Main.Live } sampleLibrary.queue
                            , watchHistory = [ sampleEpisode "hist" ]
                            , discover = [ { rss = exampleUrl, episode = { ep | live = Just Main.Pending } } ]
                            , discoverAt = Just 1700000000000
                        }
                in
                lib
                    |> Main.libraryEncoder
                    |> D.decodeValue Main.libraryDecoder
                    |> Expect.equal (Ok lib)
        , test "libraryDecoder accepts JSON missing optional 'queue' key" <|
            \_ ->
                E.object
                    [ ( "channels", E.dict identity Main.channelEncoder sampleLibrary.channels )
                    , ( "episodes", E.dict identity (E.dict identity Main.episodeEncoder) sampleLibrary.episodes )
                    , ( "watched", E.list E.string (Set.toList sampleLibrary.watched) )
                    ]
                    |> D.decodeValue Main.libraryDecoder
                    |> Result.map (.queue >> Dict.isEmpty)
                    |> Expect.equal (Ok True)
        , test "channelDecoder prefers thumb, then episode_thumb, then no thumb" <|
            \_ ->
                [ ( Nothing, Just "https://ep.example.com/t.jpg" )
                , ( Just "https://primary.example.com/t.jpg", Just "https://fallback.example.com/t.jpg" )
                , ( Nothing, Nothing )
                ]
                    |> List.map
                        (\( thumb, episodeThumb ) ->
                            ( ( thumb, episodeThumb )
                            , E.object
                                ([ ( "title", E.string "X" )
                                 , ( "description", E.string "d" )
                                 , ( "thumb", Maybe.withDefault E.null (Maybe.map E.string thumb) )
                                 , ( "rss", E.string "https://ex.example.com/f.xml" )
                                 ]
                                    ++ (episodeThumb |> Maybe.map (\t -> [ ( "episode_thumb", E.string t ) ]) |> Maybe.withDefault [])
                                )
                                |> D.decodeValue Main.channelDecoder
                                |> Result.map (.thumb >> Maybe.map Url.toString)
                            )
                        )
                    |> Expect.equal
                        [ ( ( Nothing, Just "https://ep.example.com/t.jpg" ), Ok (Just "https://ep.example.com/t.jpg") )
                        , ( ( Just "https://primary.example.com/t.jpg", Just "https://fallback.example.com/t.jpg" ), Ok (Just "https://primary.example.com/t.jpg") )
                        , ( ( Nothing, Nothing ), Ok Nothing )
                        ]
        , test "urlDecoder rejects garbage with 'Invalid URL' error" <|
            \_ ->
                case D.decodeValue Main.urlDecoder (E.string "not a url") of
                    Ok _ ->
                        Expect.fail "expected Err, got Ok"

                    Err err ->
                        D.errorToString err
                            |> String.contains "Invalid URL"
                            |> Expect.equal True
        ]



-- ============================================================
-- Parse helpers
-- ============================================================


parseHelpers : Test
parseHelpers =
    describe "Pure parse helpers"
        [ test "displayDate: an Atom or RSS date shows as its day, and an unknown form shows as is" <|
            \_ ->
                [ "2026-12-03T18:30:28+00:00", "Mon, 01 Jan 2024 12:00:00 GMT", "5 Feb 2024 08:00 +0100", "2024-13-01", "yesterday" ]
                    |> List.map Main.displayDate
                    |> Expect.equal [ "3 Dec 2026", "1 Jan 2024", "5 Feb 2024", "2024-13-01", "yesterday" ]
        , test "feedResponse: only a 503 is Busy, a Busy body passes through, and any other 503 body becomes 'Server error: 503'" <|
            \_ ->
                let
                    meta code =
                        { url = "/proxy/rss/x", statusCode = code, statusText = "", headers = Dict.empty }
                in
                [ Main.feedResponse (Http.BadStatus_ (meta 503) "Busy: 40 MB in flight. Retry in a few seconds.")
                , Main.feedResponse (Http.BadStatus_ (meta 503) "<!DOCTYPE html><title>Cloudflare</title>")
                , Main.feedResponse (Http.BadStatus_ (meta 500) "Network error")
                , Main.feedResponse (Http.GoodStatus_ (meta 200) "<rss/>")
                ]
                    |> Expect.equal
                        [ Err (Main.Busy "Busy: 40 MB in flight. Retry in a few seconds.")
                        , Err (Main.Busy "Server error: 503")
                        , Err (Main.Failed "Server error 500: Network error")
                        , Ok "<rss/>"
                        ]
        , test "searchResponse: a 400 keeps the server's message, a Cloudflare 503 becomes 'Server error: 503'" <|
            \_ ->
                let
                    meta code =
                        { url = "/search?q=tag%3A", statusCode = code, statusText = "", headers = Dict.empty }
                in
                [ Main.searchResponse (Http.BadStatus_ (meta 400) "Expected a search term or tag:name in q, received \"tag:\". Example: /search?q=rust")
                , Main.searchResponse (Http.BadStatus_ (meta 503) "<!DOCTYPE html><title>Cloudflare</title>")
                , Main.searchResponse Http.Timeout_
                , Main.searchResponse (Http.GoodStatus_ (meta 200) "[]")
                ]
                    |> Expect.equal
                        [ Err "Server error 400: Expected a search term or tag:name in q, received \"tag:\". Example: /search?q=rust"
                        , Err "Server error: 503"
                        , Err "Expected the server to answer before the timeout, received no answer. Check your connection, then retry."
                        , Ok []
                        ]
        , test "startSearch: a URL-like query that is not a URL fails; an empty or blank query yields no results; none sends a request" <|
            \_ ->
                [ "https://", "", "   " ]
                    |> List.map (Main.startSearch >> Tuple.first)
                    |> Expect.equal
                        [ Main.Loadable (Just (Err "Expected a feed URL like https://example.com/feed.xml, received \"https://\". Fix the URL, or search by name."))
                        , Main.Loadable (Just (Ok []))
                        , Main.Loadable (Just (Ok []))
                        ]
        , test "parseDuration: HH:MM:SS, MM:SS, raw seconds; empty, garbage, a bad segment, or four parts yield Nothing" <|
            \_ ->
                [ "01:02:03", "45:30", "90", "", "garbage", "1:xx:30", "1:2:3:4" ]
                    |> List.map Main.parseDuration
                    |> Expect.equal [ Just 3723, Just 2730, Just 90, Nothing, Nothing, Nothing, Nothing ]
        , test "episodeUrl: with rss builds an encoded channel URL, without rss returns /?e=..." <|
            \_ ->
                [ Main.episodeUrl (Just exampleUrl) "ep1", Main.episodeUrl Nothing "ep/1" ]
                    |> Expect.equal [ "/" ++ Url.percentEncode (Url.toString exampleUrl) ++ "?e=ep1", "/?e=" ++ Url.percentEncode "ep/1" ]
        , test "makeEpisodeDict: indexes episodes in order" <|
            \_ ->
                [ sampleEpisode "a", sampleEpisode "b", sampleEpisode "c" ]
                    |> Main.makeEpisodeDict
                    |> Dict.values
                    |> List.sortBy .index
                    |> List.map (\ep -> ( ep.id, ep.index ))
                    |> Expect.equal [ ( "a", 0 ), ( "b", 1 ), ( "c", 2 ) ]
        ]



-- ============================================================
-- Navigation helpers
-- ============================================================


navigation : Test
navigation =
    describe "Navigation helpers"
        [ test "navigableEpisodeIds: channel view returns feed episodes in index order" <|
            \_ ->
                Main.navigableEpisodeIds (Just ( exampleUrl, loadedFeed )) Nothing Nothing Nothing loadedLib
                    |> Expect.equal ( [ "feed-ep-1", "feed-ep-2" ], Just exampleUrl )
        , test "navigableEpisodeIds: empty library, failed library, or active search → []" <|
            \_ ->
                [ ( Nothing, Ok emptyLibrary ), ( Nothing, Err "x" ), ( Just { query = "x", results = Main.Loadable Nothing }, loadedLib ) ]
                    |> List.map (\( search, lib ) -> Main.navigableEpisodeIds Nothing search Nothing Nothing lib)
                    |> Expect.equal (List.repeat 3 ( [], Nothing ))
        , test "navigableEpisodeIds: my feed without a snapshot drops watched queue items; with one it walks new queue items, then the snapshot" <|
            \_ ->
                let
                    lib =
                        { sampleLibrary
                            | queue = Dict.fromList [ ( "a", sampleEpisode "a" ), ( "b", sampleEpisode "b" ), ( "new", sampleEpisode "new" ) ]
                            , watched = Set.fromList [ "b" ]
                        }

                    snap =
                        Just [ sampleEpisode "b", sampleEpisode "a" ]
                in
                [ ( Nothing, Nothing ), ( snap, Nothing ), ( snap, Just (Set.singleton "x") ) ]
                    |> List.map (\( s, refreshing ) -> Main.navigableEpisodeIds Nothing Nothing s refreshing (Ok lib) |> Tuple.first)
                    |> Expect.equal [ [ "a", "new" ], [ "new", "b", "a" ], [ "b", "a" ] ]
        , test "findSelectedEpisode: queue hit, channel-episode fallback, watch-history fallback, unknown id, no id, channel feed first" <|
            \_ ->
                [ ( Just "ep3", Nothing, loadedLib )
                , ( Just "ep1", Nothing, loadedLib )
                , ( Just "hist-1", Nothing, Ok { sampleLibrary | watchHistory = [ sampleEpisode "hist-1" ] } )
                , ( Just "who-knows", Nothing, loadedLib )
                , ( Nothing, Nothing, loadedLib )
                , ( Just "feed-ep-1", Just ( exampleUrl, loadedFeed ), loadedLib )
                ]
                    |> List.map (\( episodeId, channel, library ) -> Main.findSelectedEpisode episodeId channel library |> Maybe.map (Tuple.mapBoth .id (Maybe.map .title)))
                    |> Expect.equal [ Just ( "ep3", Nothing ), Just ( "ep1", Just "Sample Channel" ), Just ( "hist-1", Nothing ), Nothing, Nothing, Just ( "feed-ep-1", Just "Sample Channel" ) ]
        , test "refreshChannel: a channel with no stored episodes queues only the 3 most recent" <|
            \_ ->
                let
                    rss =
                        Url.toString exampleUrl

                    feed =
                        { sampleFeed
                            | episodes =
                                List.range 0 9
                                    |> List.map (\i -> ( "r" ++ String.fromInt i, sampleEpisode ("r" ++ String.fromInt i) |> (\ep -> { ep | index = i }) ))
                                    |> Dict.fromList
                        }
                in
                Main.refreshChannel rss feed { emptyLibrary | channels = Dict.fromList [ ( rss, sampleChannel ) ], episodes = Dict.fromList [ ( rss, Dict.empty ) ] }
                    |> .queue
                    |> Dict.keys
                    |> Expect.equal [ "r0", "r1", "r2" ]
        , test "refreshChannel: a queued live episode goes live with its feed and leaves when the stream ends" <|
            \_ ->
                let
                    rss =
                        Url.toString exampleUrl

                    stream status =
                        sampleEpisode "s" |> (\ep -> { ep | live = Just status })

                    feedOf eps =
                        { sampleFeed | episodes = eps |> List.map (\ep -> ( ep.id, ep )) |> Dict.fromList }

                    step eps ( lib, seen ) =
                        let
                            next =
                                Main.refreshChannel rss (feedOf eps) lib
                        in
                        ( next, seen ++ [ next.queue |> Dict.map (\_ -> .live) |> Dict.toList ] )
                in
                [ [ stream Main.Pending, sampleEpisode "v" ], [ stream Main.Live, sampleEpisode "v" ], [ sampleEpisode "v" ] ]
                    |> List.foldl step ( { emptyLibrary | channels = Dict.fromList [ ( rss, sampleChannel ) ] }, [] )
                    |> Tuple.second
                    |> Expect.equal
                        [ [ ( "s", Just Main.Pending ), ( "v", Nothing ) ]
                        , [ ( "s", Just Main.Live ), ( "v", Nothing ) ]
                        , [ ( "v", Nothing ) ]
                        ]
        , test "unsubscribeChannel: the channel's queued episodes leave, and another channel's stay" <|
            \_ ->
                let
                    lib =
                        Main.unsubscribeChannel "r"
                            { emptyLibrary
                                | channels = Dict.fromList [ ( "r", sampleChannel ), ( "q", sampleChannel ) ]
                                , episodes = Dict.fromList [ ( "r", Dict.fromList [ ( "a", sampleEpisode "a" ) ] ), ( "q", Dict.empty ) ]
                                , queue = Dict.fromList [ ( "a", sampleEpisode "a" ), ( "b", sampleEpisode "b" ) ]
                            }
                in
                ( Dict.keys lib.channels, Dict.keys lib.episodes, Dict.keys lib.queue )
                    |> Expect.equal ( [ "q" ], [ "q" ], [ "b" ] )
        , test "decodeLibrary: a history entry drops its live status, and a queued one keeps it" <|
            \_ ->
                let
                    stream =
                        sampleEpisode "s" |> (\ep -> { ep | live = Just Main.Live })
                in
                Main.libraryEncoder { emptyLibrary | watchHistory = [ stream ], queue = Dict.fromList [ ( "s", stream ) ] }
                    |> Main.decodeLibrary
                    |> Result.map (\lib -> ( List.map .live lib.watchHistory, Dict.values lib.queue |> List.map .live ))
                    |> Expect.equal (Ok ( [ Nothing ], [ Just Main.Live ] ))
        , test "refreshShownChannel: a shown channel gains the refreshed episodes, and the playing episode keeps its src but takes its new place" <|
            \_ ->
                let
                    moved ep =
                        { ep | src = thumbUrl, index = 1 }

                    shown =
                        Just ( exampleUrl, Main.Loadable (Just (Ok { sampleFeed | episodes = Dict.fromList [ ( "a", sampleEpisode "a" ) ] })) )

                    fresh =
                        { sampleFeed | episodes = Dict.fromList [ ( "a", moved (sampleEpisode "a") ), ( "b", sampleEpisode "b" ) ] }

                    places channel =
                        case channel of
                            Just ( _, Main.Loadable (Just (Ok feed)) ) ->
                                Dict.map (\_ ep -> ( ep.src, ep.index )) feed.episodes |> Dict.toList

                            _ ->
                                []
                in
                [ Url.toString exampleUrl, "https://other.example/feed" ]
                    |> List.map (\rss -> Main.refreshShownChannel (Just "a") rss fresh shown |> places)
                    |> Expect.equal [ [ ( "a", ( exampleUrl, 1 ) ), ( "b", ( exampleUrl, 0 ) ) ], [ ( "a", ( exampleUrl, 0 ) ) ] ]
        ]



-- ============================================================
-- Feed XML decoders
-- ============================================================
-- Shaped like the Podcasting 2.0 spec example for podcast:liveItem.


liveXml : String
liveXml =
    """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
  <channel>
    <title>Live Podcast</title>
    <description>Has live items</description>
    <link>https://live.example.com</link>
    <item>
      <guid>vod-1</guid>
      <title>Old show</title>
      <enclosure url="https://live.example.com/old.mp3" length="1" type="audio/mpeg" />
    </item>
    <podcast:liveItem status="live" start="2021-09-26T07:30:00.000-0600" end="2021-09-26T08:30:00.000-0600">
      <title>Podcasting 2.0 Live Show</title>
      <description>Streaming now</description>
      <link>https://live.example.com/live</link>
      <guid isPermaLink="false">e32b4890-983b-4ce5-8b46-f2a6eb4b39be</guid>
      <enclosure url="https://live.example.com/stream/index.m3u8" length="0" type="application/x-mpegURL" />
    </podcast:liveItem>
    <podcast:liveItem status="pending" start="2031-09-26T07:30:00.000-0600" end="2031-09-26T08:30:00.000-0600">
      <title>Next show</title>
      <guid isPermaLink="false">pending-1</guid>
      <enclosure url="https://live.example.com/next/index.m3u8" length="0" type="application/x-mpegURL" />
    </podcast:liveItem>
    <podcast:liveItem status="ended" start="2020-09-26T07:30:00.000-0600" end="2020-09-26T08:30:00.000-0600">
      <title>Past show</title>
      <guid isPermaLink="false">ended-1</guid>
      <enclosure url="https://live.example.com/past/index.m3u8" length="0" type="application/x-mpegURL" />
    </podcast:liveItem>
  </channel>
</rss>"""


podcastXml : String
podcastXml =
    """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
  <channel>
    <title>Test Podcast</title>
    <description>A sample podcast</description>
    <link>https://podcast.example.com</link>
    <lastBuildDate>Mon, 01 Jan 2024 12:00:00 GMT</lastBuildDate>
    <itunes:image href="https://podcast.example.com/cover.jpg" />
    <item>
      <guid>pod-ep-1</guid>
      <title>Pod Episode 1</title>
      <description>First episode</description>
      <pubDate>Mon, 01 Jan 2024 12:00:00 GMT</pubDate>
      <itunes:duration>01:02:03</itunes:duration>
      <itunes:season>1</itunes:season>
      <itunes:episode>1</itunes:episode>
      <itunes:explicit>no</itunes:explicit>
      <enclosure url="https://podcast.example.com/ep1.mp3" length="12345" type="audio/mpeg" />
    </item>
    <item>
      <guid>pod-ep-2</guid>
      <title>Pod Episode 2</title>
      <description>Second</description>
      <pubDate>Tue, 02 Jan 2024 12:00:00 GMT</pubDate>
      <itunes:duration>45:30</itunes:duration>
      <enclosure url="https://podcast.example.com/ep2.mp3" length="54321" type="audio/mpeg" />
    </item>
  </channel>
</rss>"""


youtubeXml : String
youtubeXml =
    """<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
  <title>Test YouTube Channel</title>
  <author>
    <name>YT Author</name>
    <uri>https://www.youtube.com/channel/UCabc</uri>
  </author>
  <entry>
    <id>yt:video:vid1</id>
    <yt:videoId>vid1</yt:videoId>
    <title>YT Video 1</title>
    <published>2024-01-01T00:00:00Z</published>
    <link rel="alternate" href="https://www.youtube.com/watch?v=vid1" />
    <media:group>
      <media:description>First YT video</media:description>
      <media:thumbnail url="https://i.ytimg.com/vi/vid1/hqdefault.jpg" />
    </media:group>
  </entry>
  <entry>
    <id>yt:video:vid2</id>
    <yt:videoId>vid2</yt:videoId>
    <title>YT Video 2 (Shorts)</title>
    <published>2024-01-02T00:00:00Z</published>
    <link rel="alternate" href="https://www.youtube.com/shorts/vid2" />
    <media:group>
      <media:description>Short</media:description>
      <media:thumbnail url="https://i.ytimg.com/vi/vid2/hqdefault.jpg" />
    </media:group>
  </entry>
</feed>"""


feedDecoders : Test
feedDecoders =
    describe "Feed XML decoders"
        [ test "feedDecoder parses a podcast RSS feed and its episode durations" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl) podcastXml
                    |> Result.map (\f -> ( f.channel.title, f.episodes |> Dict.values |> List.filterMap .durationSeconds |> List.sort ))
                    |> Expect.equal (Ok ( "Test Podcast", [ 2730, 3723 ] ))
        , test "feedDecoder parses an RSS 1.0 feed, whose items are siblings of its channel" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl)
                    """<?xml version="1.0"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/">
  <channel rdf:about="https://r.example/"><title>R</title><link>https://r.example/</link><description>d</description></channel>
  <item rdf:about="https://r.example/1"><title>Item 1</title><link>https://r.example/1</link></item>
  <item rdf:about="https://r.example/2"><title>Item 2</title><link>https://r.example/2</link></item>
</rdf:RDF>"""
                    |> Result.map (\f -> ( f.channel.title, f.episodes |> Dict.values |> List.map (.src >> Url.toString) |> List.sort ))
                    |> Expect.equal (Ok ( "R", [ "https://r.example/1", "https://r.example/2" ] ))
        , test "podcast feed: an item without an enclosure does not take the enclosure from the other items, and one without a title is Untitled" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl)
                    """<rss version="2.0"><channel>
  <title>P</title><link>https://p.example/</link>
  <item><guid>p-1</guid><title>Episode</title><link>https://p.example/page/1</link><enclosure url="https://p.example/1.mp3" length="1" type="audio/mpeg" /></item>
  <item><guid>p-2</guid><link>https://p.example/page/2</link></item>
  <item><guid>p-3</guid><title> </title><link>https://p.example/page/3</link></item>
</channel></rss>"""
                    |> Result.map (.episodes >> Dict.values >> List.map (\e -> ( e.id, e.title, Url.toString e.src )) >> List.sort)
                    |> Expect.equal
                        (Ok
                            [ ( "p-1", "Episode", "https://p.example/1.mp3" )
                            , ( "p-2", "Untitled", "https://p.example/page/2" )
                            , ( "p-3", "Untitled", "https://p.example/page/3" )
                            ]
                        )
        , test "podcast feed: a padded season parses, and a bad episode number or duration decodes to Nothing" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl)
                    """<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
  <title>S</title><link>https://s.example/</link>
  <item>
    <guid>s-1</guid><title>T</title>
    <itunes:season> 2 </itunes:season><itunes:episode>abc</itunes:episode><itunes:duration>1:xx:30</itunes:duration>
    <enclosure url="https://s.example/1.mp3" length="1" type="audio/mpeg" />
  </item>
</channel></rss>"""
                    |> Result.map (.episodes >> Dict.get "s-1" >> Maybe.map (\e -> ( e.season, e.episodeNum, e.durationSeconds )))
                    |> Expect.equal (Ok (Just ( Just 2, Nothing, Nothing )))
        , test "liveItem: live and pending decode with status, ended is dropped, live sorts first" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl) liveXml
                    |> Result.map
                        (\f ->
                            f.episodes
                                |> Dict.values
                                |> List.sortBy .index
                                |> List.map (\ep -> ( ep.id, ep.live, Url.toString ep.src ))
                        )
                    |> Expect.equal
                        (Ok
                            [ ( "e32b4890-983b-4ce5-8b46-f2a6eb4b39be", Just Main.Live, "https://live.example.com/stream/index.m3u8" )
                            , ( "pending-1", Just Main.Pending, "https://live.example.com/next/index.m3u8" )
                            , ( "vod-1", Nothing, "https://live.example.com/old.mp3" )
                            ]
                        )
        , test "liveItem: an ended item without enclosure, a live item without enclosure, or an item without status is skipped, the feed still decodes" <|
            \_ ->
                [ "<podcast:liveItem status=\"ended\"><title>Bare</title></podcast:liveItem>"
                , "<podcast:liveItem status=\"live\"><title>NoStream</title><guid>ns</guid></podcast:liveItem>"
                , "<podcast:liveItem><title>NoStatus</title><guid>nst</guid></podcast:liveItem>"
                ]
                    |> List.map
                        (\snippet ->
                            ( snippet
                            , X.run (Main.feedDecoder exampleUrl) (String.replace "</channel>" (snippet ++ "</channel>") liveXml)
                                |> Result.map (.episodes >> Dict.keys >> List.sort)
                            )
                        )
                    |> List.filter (Tuple.second >> (/=) (Ok [ "e32b4890-983b-4ce5-8b46-f2a6eb4b39be", "pending-1", "vod-1" ]))
                    |> Expect.equal []
        , test "liveItem: a live item without start still plays" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl)
                    (String.replace " start=\"2021-09-26T07:30:00.000-0600\"" "" liveXml)
                    |> Result.map (.episodes >> Dict.get "e32b4890-983b-4ce5-8b46-f2a6eb4b39be" >> Maybe.map .live)
                    |> Expect.equal (Ok (Just (Just Main.Live)))
        , test "liveItem: a live item sharing a guid with a regular item stays live" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl)
                    (String.replace "<guid>vod-1</guid>" "<guid>pending-1</guid>" liveXml)
                    |> Result.map (.episodes >> Dict.get "pending-1" >> Maybe.map .live)
                    |> Expect.equal (Ok (Just (Just Main.Pending)))
        , test "an episode row and the player title show the live status" <|
            \_ ->
                let
                    ep =
                        sampleEpisode "x"
                in
                Expect.all
                    [ \_ -> Main.viewLive (Just Main.Live) |> Query.fromHtml |> Query.has [ Sel.class "live", Sel.text "LIVE" ]
                    , \_ -> Main.viewLive (Just Main.Pending) |> Query.fromHtml |> Query.has [ Sel.class "pending", Sel.text "UPCOMING" ]
                    , \_ -> Main.viewEpisodeCard Nothing Nothing True { ep | live = Just Main.Live } |> Query.fromHtml |> Query.has [ Sel.class "live-label" ]
                    , \_ -> Main.viewEpisodeCard Nothing Nothing True ep |> Query.fromHtml |> Query.hasNot [ Sel.class "live-label" ]
                    ]
                    ()
        , test "an episode card shows its channel name beside the date, except on the channel's own page" <|
            \_ ->
                let
                    base =
                        sampleEpisode "x"

                    ep =
                        { base | channelTitle = Just "Khan Academy", publishedAt = Just "2026-12-03T18:30:28+00:00" }
                in
                Expect.all
                    [ \_ -> Main.viewEpisodeCard Nothing (Just exampleUrl) True ep |> Query.fromHtml |> Query.find [ Sel.class "episode-meta" ] |> Query.has [ Sel.text "Khan Academy · 3 Dec 2026" ]
                    , \_ -> Main.viewEpisodeCard Nothing (Just exampleUrl) False ep |> Query.fromHtml |> Query.find [ Sel.class "episode-meta" ] |> Query.hasNot [ Sel.text "Khan Academy" ]
                    ]
                    ()
        , test "a channel card offers subscribe only when the library loaded" <|
            \_ ->
                Expect.all
                    [ \_ -> Main.viewChannelCard (Just emptyLibrary) sampleChannel |> Query.fromHtml |> Query.has [ Sel.class "card-action" ]
                    , \_ -> Main.viewChannelCard Nothing sampleChannel |> Query.fromHtml |> Query.hasNot [ Sel.class "card-action" ]
                    ]
                    ()
        , test "feedDecoder parses a YouTube channel feed and flags a /shorts/ link as isShort" <|
            \_ ->
                X.run (Main.feedDecoder exampleUrl) youtubeXml
                    |> Result.map
                        (\f ->
                            ( f.channel.title
                            , f.episodes
                                |> Dict.values
                                |> List.map (\ep -> ( ep.title, ep.isShort ))
                                |> List.sortBy Tuple.first
                            )
                        )
                    |> Expect.equal
                        (Ok
                            ( "Test YouTube Channel"
                            , [ ( "YT Video 1", False )
                              , ( "YT Video 2 (Shorts)", True )
                              ]
                            )
                        )
        , test "feedDecoder names an uploads playlist after its author, reads an Atom feed's media links, and flags a #short tag" <|
            \_ ->
                [ youtubeXml
                    |> String.replace "<title>Test YouTube Channel</title>" "<yt:playlistId>UULFabc</yt:playlistId><title>Videos</title>"
                    |> String.replace "First YT video" "Watch #Shorts"
                , """<feed xmlns="http://www.w3.org/2005/Atom"><title>Blog</title>
  <entry><id>1</id><title>A</title><link href="https://b.example/1"/><link rel="enclosure" href="https://b.example/1.mp3"/></entry>
  <entry><id>2</id><title>B</title><link rel="self" href="https://b.example/2.xml"/><link rel="alternate" href="https://b.example/2"/></entry>
</feed>"""
                ]
                    |> List.map
                        (X.run (Main.feedDecoder exampleUrl)
                            >> Result.map (\f -> ( f.channel.title, f.episodes |> Dict.values |> List.map (\ep -> ( Url.toString ep.src, ep.isShort )) ))
                        )
                    |> Expect.equal
                        [ Ok ( "YT Author", [ ( "https://www.youtube.com/embed/vid1", True ), ( "https://www.youtube.com/embed/vid2", True ) ] )
                        , Ok ( "Blog", [ ( "https://b.example/1.mp3", False ), ( "https://b.example/2", False ) ] )
                        ]
        , test "feedDecoder decodes a feed with no channel link or author uri, and its channel takes the fetched URL" <|
            \_ ->
                [ "<rss version=\"2.0\"><channel><title>No link</title><item><guid>n-1</guid><title>T</title><link>https://n.example/1</link></item></channel></rss>"
                , String.replace "<uri>https://www.youtube.com/channel/UCabc</uri>" "" youtubeXml
                ]
                    |> List.map (X.run (Main.feedDecoder exampleUrl) >> Result.map (.channel >> .rss))
                    |> Expect.equal [ Ok exampleUrl, Ok exampleUrl ]
        , test "feedDecoder returns Err on an unknown root, on HTML, and on an RSS 1.0 feed with a bad item, which does not become an empty RSS 2.0 feed" <|
            \_ ->
                [ "<?xml version=\"1.0\"?><unknown>nope</unknown>"
                , "<!doctype html><html><body>not a feed</body></html>"
                , """<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/">
  <channel><title>R</title><link>https://r.example/</link></channel>
  <item><title>No link</title></item>
</rdf:RDF>"""
                ]
                    |> List.filter (X.run (Main.feedDecoder exampleUrl) >> Result.toMaybe >> (/=) Nothing)
                    |> Expect.equal []
        ]



-- ============================================================
-- Remix URL
-- ============================================================


sourceUrl : Main.Source -> Url.Url
sourceUrl src =
    case src of
        Main.YoutubeEmbed u ->
            u

        Main.Audio u ->
            u

        Main.Video u ->
            u


remixParse : String -> Result String Main.Remix
remixParse s =
    case Url.fromString ("https://telecast.company/remix?" ++ s) of
        Just u ->
            Main.parseRemix u

        Nothing ->
            Err ("test url did not parse: " ++ s)


expectRemixErrs : List ( String, String ) -> Expect.Expectation
expectRemixErrs bad =
    bad
        |> List.filterMap
            (\( q, want ) ->
                case remixParse q of
                    Err e ->
                        if String.contains want e then
                            Nothing

                        else
                            Just (q ++ " -> " ++ e)

                    Ok _ ->
                        Just (q ++ " decoded")
            )
        |> Expect.equal []


remixTests : Test
remixTests =
    describe "Remix"
        [ test "the readme example decodes" <|
            \_ ->
                remixParse "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=90,150&filter=grayscale&note=95:Look%20here"
                    |> Result.map (\r -> { src = Url.toString (sourceUrl r.src), start = r.start, end = r.end, filter = r.filter, notes = r.notes })
                    |> Expect.equal (Ok { src = "https://ex.example.com/a.mp4", start = 90, end = 150, filter = Just Main.Grayscale, notes = [ { at = 95, text = "Look here" } ] })
        , test "filter and notes are optional, a note keeps colons in its text" <|
            \_ ->
                remixParse "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=0,10&note=1:a:b&note=2:c"
                    |> Result.map (\r -> ( r.filter, List.map .text r.notes ))
                    |> Expect.equal (Ok ( Nothing, [ "a:b", "c" ] ))
        , test "bad inputs name expected and received, and a query that Url.Parser would drop is an error" <|
            \_ ->
                let
                    ok =
                        "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=10,20"

                    bad =
                        [ ( "", "Expected src" )
                        , ( "src=ftp%3A%2F%2Fex.example.com%2Fa.mp4&t=10,20", "received \"ftp://ex.example.com/a.mp4\"" )
                        , ( "src=javascript%3Aalert(1)&t=10,20", "Expected src" )
                        , ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4", "Expected t" )
                        , ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=10", "received \"10\"" )
                        , ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=a,20", "received \"a,20\"" )
                        , ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=-1,20", "received \"-1,20\"" )
                        , ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=20,20", "received \"20,20\"" )
                        , ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=30,20", "received \"30,20\"" )
                        , ( ok ++ "&filter=blurry", "received \"blurry\"" )
                        , ( ok ++ "&note=nocolon", "received \"nocolon\"" )
                        , ( ok ++ "&note=x:hi", "received \"x:hi\"" )
                        , ( ok ++ "&note=5:hi", "received \"5:hi\"" )
                        , ( ok ++ "&note=20:hi", "received \"20:hi\"" )
                        , ( ok ++ "&note=15:", "received \"15:\"" )
                        , ( ok ++ "&filter=sepia&filter=blur", "twice" )
                        , ( ok ++ "&t=1,2", "twice" )
                        , ( ok ++ "&note=15:100%", "received \"note=15:100%\"" )
                        , ( ok ++ "&filter=%zz", "received \"filter=%zz\"" )
                        , ( "src=https%3A%2F%2Fa.example%2Fa.mp4&src=https%3A%2F%2Fb.example%2Fb.mp4&t=1,2", "twice" )
                        , ( "src=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3Dx&t=1,2", "embed" )
                        ]
                in
                expectRemixErrs bad
        , test "a note text keeps equals signs and plus means space" <|
            \_ ->
                remixParse "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=10,20&note=15:a=b+c"
                    |> Result.map (\r -> List.map .text r.notes)
                    |> Expect.equal (Ok [ "a=b c" ])
        , test "only an exact YouTube host gets an iframe" <|
            \_ ->
                [ "https://evil.example/a.mp4?youtube"
                , "https://youtube.com.evil.example/embed/x"
                , "https://evil.youtube.com/embed/x"
                , "https://www.youtube.com/embed/x"
                , "https://youtube.com/embed/x"
                , "https://WWW.YouTube.com/embed/x"
                , "https://www.youtube-nocookie.com/embed/x"
                ]
                    |> List.map
                        (\s ->
                            remixParse ("src=" ++ Url.percentEncode s ++ "&t=1,2")
                                |> Result.map
                                    (\r ->
                                        case r.src of
                                            Main.YoutubeEmbed _ ->
                                                "youtube"

                                            Main.Audio _ ->
                                                "audio"

                                            Main.Video _ ->
                                                "video"
                                    )
                        )
                    |> Expect.equal [ Ok "video", Ok "video", Ok "video", Ok "youtube", Ok "youtube", Ok "youtube", Ok "youtube" ]
        , test "a backslash or control character in src is an error, not an iframe" <|
            \_ ->
                [ "https://evil.com\\.youtube.com/embed/x", "https://www.youtube.com\\@evil.com/embed/x", "https://ex.example.com/a\t.mp4", "https://ex.example.com/a\u{0000}.mp4" ]
                    |> List.map (\s -> ( "src=" ++ Url.percentEncode s ++ "&t=1,2", "Expected src without a backslash or control character" ))
                    |> expectRemixErrs
        , test "the player kind and src come from the decoded source" <|
            \_ ->
                let
                    check q expectation =
                        \_ ->
                            case remixParse q of
                                Ok r ->
                                    Main.viewRemix 0 { link = "", result = Ok r } |> Query.fromHtml |> expectation

                                Err e ->
                                    Expect.fail e
                in
                Expect.all
                    [ check "src=https%3A%2F%2Fwww.youtube.com%2Fembed%2Fabc%3Frel%3D0&t=1,2"
                        (Query.has [ Sel.tag "iframe", Sel.attribute (A.attribute "sandbox" "allow-scripts allow-same-origin allow-presentation allow-popups"), Sel.attribute (A.src "https://www.youtube.com/embed/abc?rel=0&start=1&end=2") ])
                    , check "src=https%3A%2F%2Fex.example.com%2Fa.MP3&t=1,2" (Query.has [ Sel.tag "audio", Sel.attribute (A.src "https://ex.example.com/a.MP3#t=1,2") ])
                    , check "src=https%3A%2F%2Fex.example.com%2Fa.mp4%3Fx%3D.mp3&t=1,2" (Query.has [ Sel.tag "video" ])
                    ]
                    ()
        , test "a youtube src with its own start and end gets only the clip range" <|
            \_ ->
                remixParse "src=https%3A%2F%2Fwww.youtube.com%2Fembed%2Fabc%3Fstart%3D5%26rel%3D0%26end%3D9&t=10,20"
                    |> Result.map (\r -> Url.toString (Main.youtubeClipSrc (sourceUrl r.src) r.start r.end))
                    |> Expect.equal (Ok "https://www.youtube.com/embed/abc?rel=0&start=10&end=20")
        , test "a range that prints with an exponent is an error, not an ignored fragment" <|
            \_ ->
                [ "t=1e-7,1e-6", "t=1,1e21" ]
                    |> List.map (\t -> ( "src=https%3A%2F%2Fex.example.com%2Fa.mp4&" ++ t, "plain decimal" ))
                    |> expectRemixErrs
        , test "a youtube path with dot segments is an error" <|
            \_ ->
                [ "https%3A%2F%2Fwww.youtube.com%2Fembed%2F..%2Fwatch%3Fv%3Dx", "https%3A%2F%2Fwww.youtube.com%2Fembed%2F%252e%252e%2Fwatch" ]
                    |> List.map (\s -> ( "src=" ++ s ++ "&t=1,2", "embed" ))
                    |> expectRemixErrs
        , test "a note shows for five seconds from its time" <|
            \_ ->
                let
                    notes =
                        [ { at = 95, text = "a" }, { at = 97, text = "b" } ]
                in
                [ 94.9, 95, 99.9, 100, 102 ]
                    |> List.map (\t -> List.map .text (Main.activeNotes t notes))
                    |> Expect.equal [ [], [ "a" ], [ "a", "b" ], [ "b" ], [] ]

        -- TODO: You: approve the removal of the next test, which repeats the player test and the YouTube start and end test.
        -- 1. Move its fractional bounds (#t=90.5,150.2, and YouTube bounds widened to whole seconds) into those two tests, then delete it.
        , test "the clip range reaches media as a fragment and YouTube as start and end" <|
            \_ ->
                case remixParse "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=90.5,150.2" of
                    Ok r ->
                        ( Url.toString (Main.mediaClipSrc (sourceUrl r.src) r.start r.end)
                        , Url.toString (Main.youtubeClipSrc { exampleUrl | host = "www.youtube.com", path = "/embed/abc", query = Just "rel=0" } r.start r.end)
                        )
                            |> Expect.equal
                                ( "https://ex.example.com/a.mp4#t=90.5,150.2"
                                , "https://www.youtube.com/embed/abc?rel=0&start=90&end=151"
                                )

                    Err e ->
                        Expect.fail e
        , test "the clip link starts at the current second and runs a minute" <|
            \_ ->
                Main.clipHref exampleUrl 12.9
                    |> Expect.equal "/remix?src=https%3A%2F%2Fexample.com%2Ffeed.xml&t=12,72"
        ]
