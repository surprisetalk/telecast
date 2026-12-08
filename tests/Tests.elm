module Tests exposing (..)

import Dict
import Expect
import Fuzz
import Html.Attributes as A
import Http
import Json.Decode as D
import Json.Encode as E
import Main exposing (..)
import Set
import Test exposing (..)
import Test.Html.Query as Query
import Test.Html.Selector as Sel
import Time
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
    , description = "desc " ++ id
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
    , featured = []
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
    , featured = []
    , discover = []
    , discoverAt = Nothing
    }


sampleFeed : Main.Feed
sampleFeed =
    let
        ep1 =
            sampleEpisode "feed-ep-1"

        ep2 =
            sampleEpisode "feed-ep-2"
    in
    { channel = sampleChannel
    , episodes =
        Dict.fromList
            [ ( "feed-ep-1", { ep1 | index = 0 } )
            , ( "feed-ep-2", { ep2 | index = 1 } )
            ]
    }


loadedLib : Main.Loadable Main.Library
loadedLib =
    Main.Loadable (Just (Ok sampleLibrary))


loadedFeed : Main.Loadable Main.Feed
loadedFeed =
    Main.Loadable (Just (Ok sampleFeed))


unloaded : Main.Loadable a
unloaded =
    Main.Loadable Nothing



-- ============================================================
-- Library codecs
-- ============================================================


libraryCodecs : Test
libraryCodecs =
    describe "Library codecs"
        [ test "libraryEncoder → libraryDecoder round-trips sample library" <|
            \_ ->
                sampleLibrary
                    |> Main.libraryEncoder
                    |> D.decodeValue Main.libraryDecoder
                    |> Result.map libraryShape
                    |> Expect.equal (Ok (libraryShape sampleLibrary))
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
        , test "libraryDecoder ignores legacy 'history' and 'settings' keys" <|
            \_ ->
                E.object
                    [ ( "channels", E.object [] )
                    , ( "episodes", E.object [] )
                    , ( "queue", E.object [] )
                    , ( "watched", E.list E.string [] )
                    , ( "history", E.object [] )
                    , ( "settings", E.object [] )
                    ]
                    |> D.decodeValue Main.libraryDecoder
                    |> Result.map (.channels >> Dict.isEmpty)
                    |> Expect.equal (Ok True)
        , test "channelDecoder uses episode_thumb when thumb is null" <|
            \_ ->
                E.object
                    [ ( "title", E.string "X" )
                    , ( "description", E.string "d" )
                    , ( "thumb", E.null )
                    , ( "episode_thumb", E.string "https://ep.example.com/t.jpg" )
                    , ( "rss", E.string "https://ex.example.com/f.xml" )
                    ]
                    |> D.decodeValue Main.channelDecoder
                    |> Result.map (.thumb >> Maybe.map Url.toString)
                    |> Expect.equal (Ok (Just "https://ep.example.com/t.jpg"))
        , test "channelDecoder uses thumb when present (episode_thumb ignored)" <|
            \_ ->
                E.object
                    [ ( "title", E.string "X" )
                    , ( "description", E.string "d" )
                    , ( "thumb", E.string "https://primary.example.com/t.jpg" )
                    , ( "episode_thumb", E.string "https://fallback.example.com/t.jpg" )
                    , ( "rss", E.string "https://ex.example.com/f.xml" )
                    ]
                    |> D.decodeValue Main.channelDecoder
                    |> Result.map (.thumb >> Maybe.map Url.toString)
                    |> Expect.equal (Ok (Just "https://primary.example.com/t.jpg"))
        , test "channelDecoder falls back to null thumb when neither present" <|
            \_ ->
                E.object
                    [ ( "title", E.string "X" )
                    , ( "description", E.string "d" )
                    , ( "thumb", E.null )
                    , ( "rss", E.string "https://ex.example.com/f.xml" )
                    ]
                    |> D.decodeValue Main.channelDecoder
                    |> Result.map .thumb
                    |> Expect.equal (Ok Nothing)
        , test "urlDecoder accepts valid URL" <|
            \_ ->
                E.string "https://example.com/x"
                    |> D.decodeValue Main.urlDecoder
                    |> Result.map Url.toString
                    |> Expect.equal (Ok "https://example.com/x")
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


{-| Shape comparison that ignores Dict internal ordering by converting to lists.
-}
libraryShape : Main.Library -> List String
libraryShape lib =
    [ "channels:" ++ String.fromInt (Dict.size lib.channels)
    , "episodes:" ++ String.fromInt (Dict.size lib.episodes)
    , "queue:" ++ String.fromInt (Dict.size lib.queue)
    , "watched:" ++ String.fromInt (Set.size lib.watched)
    , "channel-titles:" ++ String.join "," (lib.channels |> Dict.values |> List.map .title)
    , "episode-ids:" ++ String.join "," (lib.episodes |> Dict.values |> List.concatMap Dict.keys |> List.sort)
    , "queue-ids:" ++ String.join "," (Dict.keys lib.queue)
    ]



-- ============================================================
-- Parse helpers
-- ============================================================


parseHelpers : Test
parseHelpers =
    describe "Pure parse helpers"
        [ test "feedResponse: only a 503 is Busy, and it keeps the body that says what is loading" <|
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
                        , Err (Main.Failed (Http.BadStatus 500))
                        , Ok "<rss/>"
                        ]
        , test "parseDuration: HH:MM:SS, MM:SS, and raw seconds" <|
            \_ ->
                [ "01:02:03", "45:30", "90" ]
                    |> List.map Main.parseDuration
                    |> Expect.equal [ Just 3723, Just 2730, Just 90 ]
        , test "parseDuration: empty, garbage, and a bad segment yield Nothing" <|
            \_ ->
                [ "", "garbage", "1:xx:30", "1:2:3:4" ]
                    |> List.map Main.parseDuration
                    |> Expect.equal [ Nothing, Nothing, Nothing, Nothing ]
        , test "episodeUrl: with rss builds encoded URL" <|
            \_ ->
                Main.episodeUrl (Just exampleUrl) "ep1"
                    |> Expect.equal ("/" ++ Url.percentEncode (Url.toString exampleUrl) ++ "?e=ep1")
        , test "episodeUrl: without rss returns /?e=..." <|
            \_ ->
                Main.episodeUrl Nothing "ep/1"
                    |> Expect.equal ("/?e=" ++ Url.percentEncode "ep/1")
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
                Main.navigableEpisodeIds (Just ( exampleUrl, loadedFeed )) Nothing loadedLib
                    |> Expect.equal ( [ "feed-ep-1", "feed-ep-2" ], Just exampleUrl )
        , test "navigableEpisodeIds: my feed returns queue ids" <|
            \_ ->
                Main.navigableEpisodeIds Nothing Nothing loadedLib
                    |> Expect.equal ( [ "ep3" ], Nothing )
        , test "navigableEpisodeIds: search active returns empty" <|
            \_ ->
                Main.navigableEpisodeIds Nothing (Just { query = "x", results = Main.Loadable Nothing }) loadedLib
                    |> Expect.equal ( [], Nothing )
        , test "navigableEpisodeIds: empty library → []" <|
            \_ ->
                Main.navigableEpisodeIds Nothing Nothing (Main.Loadable (Just (Ok emptyLibrary)))
                    |> Expect.equal ( [], Nothing )
        , test "navigableEpisodeIds: unloaded library → []" <|
            \_ ->
                Main.navigableEpisodeIds Nothing Nothing unloaded
                    |> Expect.equal ( [], Nothing )
        , test "navigableEpisodeIds: watched items are filtered out of queue" <|
            \_ ->
                let
                    lib =
                        { sampleLibrary
                            | queue = Dict.fromList [ ( "ep3", sampleEpisode "ep3" ), ( "ep4", sampleEpisode "ep4" ) ]
                            , watched = Set.fromList [ "ep4" ]
                        }
                in
                Main.navigableEpisodeIds Nothing Nothing (Main.Loadable (Just (Ok lib)))
                    |> Tuple.first
                    |> Expect.equal [ "ep3" ]
        , test "findSelectedEpisode: returns queue episode when id matches" <|
            \_ ->
                Main.findSelectedEpisode (Just "ep3") Nothing loadedLib
                    |> Maybe.map (Tuple.first >> .id)
                    |> Expect.equal (Just "ep3")
        , test "findSelectedEpisode: falls back to channel episodes for subscribed episode" <|
            \_ ->
                Main.findSelectedEpisode (Just "ep1") Nothing loadedLib
                    |> Maybe.map (Tuple.first >> .id)
                    |> Expect.equal (Just "ep1")
        , test "findSelectedEpisode: falls back to watch history for an unsubscribed episode" <|
            \_ ->
                Main.findSelectedEpisode (Just "hist-1") Nothing (Main.Loadable (Just (Ok { sampleLibrary | watchHistory = [ sampleEpisode "hist-1" ] })))
                    |> Maybe.map (Tuple.mapFirst .id)
                    |> Expect.equal (Just ( "hist-1", Nothing ))
        , test "findSelectedEpisode: unknown episode id → Nothing" <|
            \_ ->
                Main.findSelectedEpisode (Just "who-knows") Nothing loadedLib
                    |> Expect.equal Nothing
        , test "findSelectedEpisode: Nothing episode → Nothing" <|
            \_ ->
                Main.findSelectedEpisode Nothing Nothing loadedLib
                    |> Expect.equal Nothing
        , test "findSelectedEpisode: channel feed preferred over library lookup" <|
            \_ ->
                Main.findSelectedEpisode (Just "feed-ep-1") (Just ( exampleUrl, loadedFeed )) loadedLib
                    |> Maybe.map (Tuple.first >> .id)
                    |> Expect.equal (Just "feed-ep-1")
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
  <description>desc</description>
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


standardRssXml : String
standardRssXml =
    """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Standard RSS</title>
    <description>A standard RSS feed</description>
    <link>https://rss.example.com</link>
    <image>
      <url>https://rss.example.com/logo.png</url>
    </image>
    <item>
      <guid>rss-1</guid>
      <title>Standard Item 1</title>
      <description>First</description>
      <link>https://rss.example.com/1</link>
      <pubDate>Mon, 01 Jan 2024 12:00:00 GMT</pubDate>
    </item>
  </channel>
</rss>"""


feedDecoders : Test
feedDecoders =
    describe "Feed XML decoders"
        [ test "feedDecoder parses a podcast RSS feed" <|
            \_ ->
                X.run Main.feedDecoder podcastXml
                    |> Result.map (\f -> ( f.channel.title, Dict.size f.episodes ))
                    |> Expect.equal (Ok ( "Test Podcast", 2 ))
        , test "feedDecoder parses an RSS 1.0 feed, whose items are siblings of its channel" <|
            \_ ->
                X.run Main.feedDecoder
                    """<?xml version="1.0"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/">
  <channel rdf:about="https://r.example/"><title>R</title><link>https://r.example/</link><description>d</description></channel>
  <item rdf:about="https://r.example/1"><title>Item 1</title><link>https://r.example/1</link></item>
  <item rdf:about="https://r.example/2"><title>Item 2</title><link>https://r.example/2</link></item>
</rdf:RDF>"""
                    |> Result.map (\f -> ( f.channel.title, f.episodes |> Dict.values |> List.map (.src >> Url.toString) |> List.sort ))
                    |> Expect.equal (Ok ( "R", [ "https://r.example/1", "https://r.example/2" ] ))
        , test "feedDecoder fails an RSS 1.0 feed with a bad item, and does not show it as an empty RSS 2.0 feed" <|
            \_ ->
                X.run Main.feedDecoder
                    """<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/">
  <channel><title>R</title><link>https://r.example/</link></channel>
  <item><title>No link</title></item>
</rdf:RDF>"""
                    |> Result.toMaybe
                    |> Expect.equal Nothing
        , test "podcast feed: episode durations parsed" <|
            \_ ->
                X.run Main.feedDecoder podcastXml
                    |> Result.map (\f -> f.episodes |> Dict.values |> List.filterMap .durationSeconds |> List.sort)
                    |> Expect.equal (Ok [ 2730, 3723 ])
        , test "podcast feed: a padded season parses, and a bad episode number or duration decodes to Nothing" <|
            \_ ->
                X.run Main.feedDecoder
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
                X.run Main.feedDecoder liveXml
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
        , test "liveItem: an ended item without enclosure or start does not fail the feed" <|
            \_ ->
                X.run Main.feedDecoder
                    (String.replace "</channel>" "<podcast:liveItem status=\"ended\"><title>Bare</title></podcast:liveItem></channel>" liveXml)
                    |> Result.map (.episodes >> Dict.keys >> List.sort)
                    |> Expect.equal (Ok [ "e32b4890-983b-4ce5-8b46-f2a6eb4b39be", "pending-1", "vod-1" ])
        , test "liveItem: a live item without start still plays" <|
            \_ ->
                X.run Main.feedDecoder
                    (String.replace " start=\"2021-09-26T07:30:00.000-0600\"" "" liveXml)
                    |> Result.map (.episodes >> Dict.get "e32b4890-983b-4ce5-8b46-f2a6eb4b39be" >> Maybe.map .live)
                    |> Expect.equal (Ok (Just (Just Main.Live)))
        , test "liveItem: a live item without enclosure is skipped, the feed still decodes" <|
            \_ ->
                X.run Main.feedDecoder
                    (String.replace "</channel>" "<podcast:liveItem status=\"live\"><title>NoStream</title><guid>ns</guid></podcast:liveItem></channel>" liveXml)
                    |> Result.map (.episodes >> Dict.keys >> List.sort)
                    |> Expect.equal (Ok [ "e32b4890-983b-4ce5-8b46-f2a6eb4b39be", "pending-1", "vod-1" ])
        , test "liveItem: an item without a status attribute is skipped, the feed still decodes" <|
            \_ ->
                X.run Main.feedDecoder
                    (String.replace "</channel>" "<podcast:liveItem><title>NoStatus</title><guid>nst</guid></podcast:liveItem></channel>" liveXml)
                    |> Result.map (.episodes >> Dict.keys >> List.sort)
                    |> Expect.equal (Ok [ "e32b4890-983b-4ce5-8b46-f2a6eb4b39be", "pending-1", "vod-1" ])
        , test "liveItem: a live item sharing a guid with a regular item stays live" <|
            \_ ->
                X.run Main.feedDecoder
                    (String.replace "<guid>vod-1</guid>" "<guid>pending-1</guid>" liveXml)
                    |> Result.map (.episodes >> Dict.get "pending-1" >> Maybe.map .live)
                    |> Expect.equal (Ok (Just (Just Main.Pending)))
        , test "liveItem: episode codec keeps live status" <|
            \_ ->
                let
                    ep =
                        sampleEpisode "x"
                in
                { ep | live = Just Main.Live }
                    |> Main.episodeEncoder
                    |> D.decodeValue Main.episodeDecoder
                    |> Result.map .live
                    |> Expect.equal (Ok (Just Main.Live))
        , test "an episode row and the player title show the live status" <|
            \_ ->
                let
                    ep =
                        sampleEpisode "x"
                in
                Expect.all
                    [ \_ -> Main.viewLive (Just Main.Live) |> Query.fromHtml |> Query.has [ Sel.class "live", Sel.text "LIVE" ]
                    , \_ -> Main.viewLive (Just Main.Pending) |> Query.fromHtml |> Query.has [ Sel.class "pending", Sel.text "UPCOMING" ]
                    , \_ -> Main.viewEpisodeCard Nothing Nothing { ep | live = Just Main.Live } |> Query.fromHtml |> Query.has [ Sel.class "live-label" ]
                    , \_ -> Main.viewEpisodeCard Nothing Nothing ep |> Query.fromHtml |> Query.hasNot [ Sel.class "live-label" ]
                    ]
                    ()
        , test "feedDecoder parses a YouTube channel feed" <|
            \_ ->
                X.run Main.feedDecoder youtubeXml
                    |> Result.map (\f -> ( f.channel.title, Dict.size f.episodes ))
                    |> Expect.equal (Ok ( "Test YouTube Channel", 2 ))
        , test "YouTube feed: /shorts/ link is flagged as isShort" <|
            \_ ->
                X.run Main.feedDecoder youtubeXml
                    |> Result.map
                        (\f ->
                            f.episodes
                                |> Dict.values
                                |> List.map (\ep -> ( ep.title, ep.isShort ))
                                |> List.sortBy Tuple.first
                        )
                    |> Expect.equal
                        (Ok
                            [ ( "YT Video 1", False )
                            , ( "YT Video 2 (Shorts)", True )
                            ]
                        )
        , test "feedDecoder parses a standard RSS feed" <|
            \_ ->
                X.run Main.feedDecoder standardRssXml
                    |> Result.map (\f -> ( f.channel.title, Dict.size f.episodes ))
                    |> Expect.equal (Ok ( "Standard RSS", 1 ))
        , test "feedDecoder returns Err on unknown XML root" <|
            \_ ->
                case X.run Main.feedDecoder "<?xml version=\"1.0\"?><unknown>nope</unknown>" of
                    Ok _ ->
                        Expect.fail "expected Err on unknown XML root"

                    Err _ ->
                        Expect.pass
        , test "feedDecoder returns Err on HTML input (adversarial)" <|
            \_ ->
                case X.run Main.feedDecoder "<!doctype html><html><body>not a feed</body></html>" of
                    Ok _ ->
                        Expect.fail "expected Err on HTML input"

                    Err _ ->
                        Expect.pass
        ]



-- ============================================================
-- Round-trip fuzz (small, focused)
-- ============================================================


codecFuzz : Test
codecFuzz =
    describe "Codec fuzz"
        [ fuzz (Fuzz.list (Fuzz.map sampleEpisode (Fuzz.intRange 0 50 |> Fuzz.map String.fromInt))) "episode list round-trips through JSON" <|
            \episodes ->
                let
                    lib =
                        { emptyLibrary
                            | episodes =
                                Dict.fromList
                                    [ ( "https://ex.example.com/f.xml", episodes |> List.map (\ep -> ( ep.id, ep )) |> Dict.fromList )
                                    ]
                        }
                in
                lib
                    |> Main.libraryEncoder
                    |> D.decodeValue Main.libraryDecoder
                    |> Result.map libraryShape
                    |> Expect.equal (Ok (libraryShape lib))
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


sourceString : Main.Source -> String
sourceString =
    Url.toString << sourceUrl


kindOf : Main.Source -> String
kindOf src =
    case src of
        Main.YoutubeEmbed _ ->
            "youtube"

        Main.Audio _ ->
            "audio"

        Main.Video _ ->
            "video"


remixParse : String -> Result String Main.Remix
remixParse s =
    case Url.fromString ("https://telecast.company/remix?" ++ s) of
        Just u ->
            Main.parseRemix u

        Nothing ->
            Err ("test url did not parse: " ++ s)


remixTests : Test
remixTests =
    describe "Remix"
        [ test "the todo example decodes" <|
            \_ ->
                remixParse "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=90,150&filter=grayscale&note=95:Look%20here"
                    |> Result.map (\r -> { src = sourceString r.src, start = r.start, end = r.end, filter = r.filter, notes = r.notes })
                    |> Expect.equal (Ok { src = "https://ex.example.com/a.mp4", start = 90, end = 150, filter = Just Main.Grayscale, notes = [ { at = 95, text = "Look here" } ] })
        , test "filter and notes are optional, a note keeps colons in its text" <|
            \_ ->
                remixParse "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=0,10&note=1:a:b&note=2:c"
                    |> Result.map (\r -> ( r.filter, List.map .text r.notes ))
                    |> Expect.equal (Ok ( Nothing, [ "a:b", "c" ] ))
        , test "bad inputs name expected and received" <|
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
                        ]
                in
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
        , test "a query that Url.Parser would drop is an error, not a skipped parameter" <|
            \_ ->
                let
                    ok =
                        "src=https%3A%2F%2Fex.example.com%2Fa.mp4&t=10,20"

                    bad =
                        [ ( ok ++ "&filter=sepia&filter=blur", "twice" )
                        , ( ok ++ "&t=1,2", "twice" )
                        , ( ok ++ "&note=15:100%", "received \"note=15:100%\"" )
                        , ( ok ++ "&filter=%zz", "received \"filter=%zz\"" )
                        , ( "src=https%3A%2F%2Fa.example%2Fa.mp4&src=https%3A%2F%2Fb.example%2Fb.mp4&t=1,2", "twice" )
                        , ( "src=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3Dx&t=1,2", "embed" )
                        ]
                in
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
                    |> List.map (\s -> remixParse ("src=" ++ Url.percentEncode s ++ "&t=1,2") |> Result.map (\r -> kindOf r.src))
                    |> Expect.equal [ Ok "video", Ok "video", Ok "video", Ok "youtube", Ok "youtube", Ok "youtube", Ok "youtube" ]
        , test "a backslash or control character in src is an error, not an iframe" <|
            \_ ->
                [ "https://evil.com\\.youtube.com/embed/x", "https://www.youtube.com\\@evil.com/embed/x", "https://ex.example.com/a\t.mp4", "https://ex.example.com/a\u{0000}.mp4" ]
                    |> List.filterMap
                        (\s ->
                            case remixParse ("src=" ++ Url.percentEncode s ++ "&t=1,2") of
                                Err e ->
                                    if String.contains "Expected src without a backslash or control character" e then
                                        Nothing

                                    else
                                        Just (s ++ " -> " ++ e)

                                Ok _ ->
                                    Just (s ++ " decoded")
                        )
                    |> Expect.equal []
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
                    |> List.filterMap
                        (\t ->
                            case remixParse ("src=https%3A%2F%2Fex.example.com%2Fa.mp4&" ++ t) of
                                Err e ->
                                    if String.contains "plain decimal" e then
                                        Nothing

                                    else
                                        Just (t ++ " -> " ++ e)

                                Ok r ->
                                    Just (t ++ " decoded to " ++ Url.toString (Main.mediaClipSrc (sourceUrl r.src) r.start r.end))
                        )
                    |> Expect.equal []
        , test "a youtube path with dot segments is an error" <|
            \_ ->
                [ "https%3A%2F%2Fwww.youtube.com%2Fembed%2F..%2Fwatch%3Fv%3Dx", "https%3A%2F%2Fwww.youtube.com%2Fembed%2F%252e%252e%2Fwatch" ]
                    |> List.filterMap
                        (\s ->
                            case remixParse ("src=" ++ s ++ "&t=1,2") of
                                Err e ->
                                    if String.contains "embed" e then
                                        Nothing

                                    else
                                        Just (s ++ " -> " ++ e)

                                Ok _ ->
                                    Just (s ++ " decoded")
                        )
                    |> Expect.equal []
        , test "a note shows for five seconds from its time" <|
            \_ ->
                let
                    notes =
                        [ { at = 95, text = "a" }, { at = 97, text = "b" } ]
                in
                [ 94.9, 95, 99.9, 100, 102 ]
                    |> List.map (\t -> List.map .text (Main.activeNotes t notes))
                    |> Expect.equal [ [], [ "a" ], [ "a", "b" ], [ "b" ], [] ]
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
