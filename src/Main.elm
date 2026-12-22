port module Main exposing (..)

import Browser
import Browser.Dom
import Browser.Events
import Browser.Navigation as Nav
import Dict exposing (Dict)
import Html exposing (..)
import Html.Attributes as A exposing (class, href, id, src, title, value)
import Html.Events exposing (onClick, onInput, onSubmit)
import Http
import Json.Decode as D
import Json.Decode.Pipeline as D
import Json.Encode as E
import Process
import Set exposing (Set)
import Task
import Time
import Url exposing (Url)
import Url.Parser as P exposing ((<?>))
import Url.Parser.Query as Q
import Xml.Decode as X



-- PORTS


port librarySaving : E.Value -> Cmd msg


port libraryChanged : (D.Value -> msg) -> Sub msg



-- TYPES


type alias Id =
    String


type
    Loadable a
    -- Nothing = loading, Just (Err e) = failed, Just (Ok a) = loaded.
    = Loadable (Maybe (Result String a))


type alias Model =
    { library : Result String Library
    , key : Nav.Key
    , channel : Maybe ( Url, Loadable Feed )
    , search : Maybe SearchState
    , episode : Maybe Id
    , refreshing : Maybe (Set String) -- Nothing = idle, Just pending = refreshing RSS URLs
    , discoverPending : Maybe { pending : Set String, buffer : List DiscoverEpisode } -- batched discover refresh
    , feedSnapshot : Maybe (List Episode) -- snapshot of queue on My Feed entry; sticky across watched marks
    , showHistory : Bool
    , playerError : Maybe Id
    , position : Float -- currentTime of the playing media element, in seconds
    , remix : Maybe { link : String, result : Result String Remix } -- Just on /remix
    }


type alias DiscoverEpisode =
    { rss : Url
    , episode : Episode
    }


type alias SearchState =
    { query : String
    , results : Loadable (List Channel)
    }


type alias Feed =
    { channel : Channel
    , episodes : Dict String Episode -- keyed by episode ID
    }


type alias Library =
    { channels : Dict String Channel -- subscribed channels by RSS URL
    , episodes : Dict String (Dict String Episode) -- channel RSS -> episode ID -> Episode
    , queue : Dict String Episode -- "watch later" queue: episode ID -> Episode
    , watched : Set String -- watched episode IDs
    , watchHistory : List Episode -- most recently played first, capped
    , discover : List DiscoverEpisode -- cached recent episodes from featured channels for dimmed fill
    , discoverAt : Maybe Int -- posix millis of last discover refresh
    }


type alias Channel =
    { title : String
    , description : String
    , thumb : Maybe Url
    , rss : Url
    , author : Maybe String
    , episodeCount : Maybe Int
    , categories : Maybe (List String)
    }



-- REVIEW: Only pending and live exist in the model. An ended podcast:liveItem and an unknown status decode to Nothing and drop out of the feed, because an ended stream has no playable URL. Alternative: keep a third Ended state. It lists dead streams.


type LiveStatus
    = Pending
    | Live


type alias Episode =
    { id : Id
    , title : String
    , thumb : Maybe Url -- 16:9 video thumbnail (media:thumbnail)
    , coverArt : Maybe Url -- Square album art (itunes:image)
    , src : Url
    , index : Int
    , durationSeconds : Maybe Int
    , publishedAt : Maybe String
    , season : Maybe Int
    , episodeNum : Maybe Int
    , channelTitle : Maybe String
    , isShort : Bool
    , live : Maybe LiveStatus
    }



-- MAIN


main : Program D.Value Model Msg
main =
    Browser.application
        { init = init
        , view = view
        , update = update
        , subscriptions = subscriptions
        , onUrlRequest = LinkClicked
        , onUrlChange = UrlChanged
        }



-- INIT


decodeLibrary : D.Value -> Result String Library
decodeLibrary =
    D.decodeValue libraryDecoder
        >> Result.mapError (\e -> "Expected the saved library in localStorage to decode, received: " ++ D.errorToString e ++ ". Clear the LIBRARY key in localStorage to start over.")


init : D.Value -> Url -> Nav.Key -> ( Model, Cmd Msg )
init flags url key =
    let
        -- Browser.application sends no UrlChanged on load.
        ( m, cmd ) =
            recordPlayback <|
                route url
                    { library = decodeLibrary flags
                    , key = key
                    , channel = Nothing
                    , search = Nothing
                    , episode = Nothing
                    , refreshing = Nothing
                    , discoverPending = Nothing
                    , feedSnapshot = Nothing
                    , showHistory = False
                    , playerError = Nothing
                    , position = 0
                    , remix = Nothing
                    }
    in
    ( m
    , Cmd.batch
        [ cmd
        , searchChannels "tag:featured" FeaturedFetched
        , Task.perform (always RefreshFeeds) (Task.succeed ())
        ]
    )



-- SUBSCRIPTIONS


subscriptions : Model -> Sub Msg
subscriptions _ =
    Sub.batch
        [ libraryChanged LibraryChanged
        , Browser.Events.onKeyDown
            (D.field "key" D.string
                |> D.andThen
                    (\key ->
                        D.map4 (\tag alt ctrl meta -> tag == "INPUT" || tag == "TEXTAREA" || alt || ctrl || meta)
                            (D.at [ "target", "tagName" ] D.string)
                            (D.field "altKey" D.bool)
                            (D.field "ctrlKey" D.bool)
                            (D.field "metaKey" D.bool)
                            |> D.andThen
                                (\ignored ->
                                    -- A focused field and a browser shortcut (Ctrl+K, Ctrl+J) keep their own keys, as in public/index.html.
                                    if ignored then
                                        D.fail "ignore"

                                    else
                                        D.succeed (KeyPressed key)
                                )
                    )
            )
        ]



-- MSG


type Msg
    = FeedFetched Url (Result String Feed)
    | ChannelsFetched String (Result String (List Channel))
    | SearchEditing String
    | SearchDebounced String
    | SearchSubmitting
    | ChannelSubscribing Channel
    | InitialFeedFetched Channel (Result String Feed)
    | ChannelUnsubscribing String
    | EpisodeQueued Episode
    | EpisodeWatched Id
    | SearchUrlFetched String (Result String Feed)
    | FeaturedFetched (Result String (List Channel))
    | DiscoverFeedFetched Url (Result String Feed)
    | MaybeRefreshDiscover (List Channel) Time.Posix
    | LibraryChanged D.Value
    | LinkClicked Browser.UrlRequest
    | UrlChanged Url
    | RefreshFeeds
    | RefreshFeedFetched String (Result String Feed)
    | ChannelRetrying
    | PlayerFailed Id
    | PlayerRetrying
    | TimeUpdated Float
    | KeyPressed String
    | NoOp



-- UPDATE


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        FeedFetched rssUrl result ->
            if Maybe.map Tuple.first model.channel /= Just rssUrl then
                ( model, Cmd.none )

            else
                case result of
                    Ok feed ->
                        recordPlayback
                            ( { model | channel = Just ( rssUrl, Loadable (Just (Ok { feed | episodes = Dict.map (\_ ep -> enrichEpisodeWith feed.channel ep) feed.episodes })) ) }
                            , Cmd.none
                            )

                    Err err ->
                        ( { model | channel = Just ( rssUrl, Loadable (Just (Err err)) ) }, Cmd.none )

        ChannelsFetched query result ->
            case model.search of
                Just searchState ->
                    if searchState.query /= query then
                        ( model, Cmd.none )

                    else
                        case result of
                            Ok channels ->
                                let
                                    localMatches =
                                        Result.toMaybe model.library
                                            |> Maybe.map (.channels >> Dict.values >> List.filter (\c -> String.contains (String.toLower query) (String.toLower c.title)))
                                            |> Maybe.withDefault []

                                    localRss =
                                        localMatches |> List.map (.rss >> Url.toString) |> Set.fromList
                                in
                                ( { model
                                    | search =
                                        Just
                                            { searchState
                                                | results =
                                                    Loadable (Just (Ok (localMatches ++ List.filter (\c -> not (Set.member (Url.toString c.rss) localRss)) channels)))
                                            }
                                  }
                                , Cmd.none
                                )

                            Err err ->
                                ( { model | search = Just { searchState | results = Loadable (Just (Err err)) } }
                                , Cmd.none
                                )

                Nothing ->
                    ( model, Cmd.none )

        SearchEditing query ->
            case model.search of
                Just searchState ->
                    ( { model
                        | search =
                            Just
                                { searchState
                                    | query = query
                                    , results =
                                        -- No request has answered this query yet, so an empty list is not "no channels".
                                        if searchState.results == Loadable (Just (Ok [])) && String.length (String.trim query) >= 2 then
                                            Loadable Nothing

                                        else
                                            searchState.results
                                }
                      }
                    , Cmd.batch
                        [ Nav.replaceUrl model.key ("/?q=" ++ Url.percentEncode query)
                        , Process.sleep 600 |> Task.perform (always (SearchDebounced query))
                        ]
                    )

                Nothing ->
                    ( model, Cmd.none )

        SearchDebounced query ->
            case model.search of
                Just searchState ->
                    if searchState.query /= query then
                        ( model, Cmd.none )

                    else if String.length query < 2 then
                        -- A response for a longer query is dropped as stale, so clear its spinner.
                        ( { model | search = Just { searchState | results = Loadable (Just (Ok [])) } }, Cmd.none )

                    else
                        let
                            ( results, cmd ) =
                                startSearch query
                        in
                        ( { model | search = Just { searchState | results = results } }, cmd )

                Nothing ->
                    ( model, Cmd.none )

        SearchSubmitting ->
            case model.search of
                Just searchState ->
                    if searchState.query == "tag:saved" then
                        ( model, Nav.pushUrl model.key "/?tag=saved" )

                    else
                        let
                            ( results, cmd ) =
                                startSearch searchState.query
                        in
                        ( { model | search = Just { searchState | results = results } }
                        , Cmd.batch [ Nav.pushUrl model.key ("/?q=" ++ Url.percentEncode searchState.query), cmd ]
                        )

                Nothing ->
                    ( model, Cmd.none )

        ChannelSubscribing channel ->
            let
                channelId =
                    Url.toString channel.rss
            in
            case model.channel of
                Just ( _, Loadable (Just (Ok feed)) ) ->
                    let
                        enrichedEpisodes =
                            Dict.map (\_ ep -> enrichEpisodeWith channel ep) feed.episodes
                    in
                    withLibrary
                        (\lib ->
                            { lib
                                | channels = Dict.insert channelId channel lib.channels
                                , episodes = Dict.insert channelId enrichedEpisodes lib.episodes
                                , queue = Dict.union (recentThree enrichedEpisodes) lib.queue
                            }
                        )
                        model

                _ ->
                    -- No feed loaded (e.g. from search results): subscribe immediately,
                    -- then fetch the feed so we can queue the 3 most recent episodes.
                    let
                        ( modelWithChannel, saveCmd ) =
                            withLibrary
                                (\lib ->
                                    { lib | channels = Dict.insert channelId channel lib.channels }
                                )
                                model
                    in
                    ( modelWithChannel
                    , Cmd.batch
                        [ saveCmd
                        , fetchFeed channel.rss (InitialFeedFetched channel)
                        ]
                    )

        InitialFeedFetched channel (Ok feed) ->
            let
                rss =
                    Url.toString channel.rss

                enrichedEpisodes =
                    Dict.map (\_ ep -> enrichEpisodeWith channel ep) feed.episodes
            in
            withLibrary
                (\lib ->
                    if Dict.member rss lib.channels then
                        { lib
                            | episodes = Dict.insert rss enrichedEpisodes lib.episodes
                            , queue = Dict.union (recentThree enrichedEpisodes) lib.queue
                        }

                    else
                        lib
                )
                model

        InitialFeedFetched _ (Err _) ->
            ( model, Cmd.none )

        ChannelUnsubscribing channelId ->
            withLibrary (unsubscribeChannel channelId) model

        EpisodeQueued episode ->
            let
                snapshot =
                    case model.feedSnapshot of
                        Just eps ->
                            if List.any (\e -> e.id == episode.id) eps then
                                Just eps

                            else
                                Just (episode :: eps)

                        Nothing ->
                            Nothing
            in
            withLibrary
                (\lib -> { lib | queue = Dict.insert episode.id episode lib.queue })
                { model | feedSnapshot = snapshot }

        EpisodeWatched episodeId ->
            withLibrary
                (\lib -> { lib | watched = Set.insert episodeId lib.watched })
                model

        SearchUrlFetched query result ->
            case model.search of
                Just searchState ->
                    if searchState.query == query then
                        ( { model
                            | search =
                                Just
                                    { searchState
                                        | results =
                                            Loadable
                                                (Just
                                                    (result
                                                        |> Result.map
                                                            (\feed -> [ feed.channel ])
                                                    )
                                                )
                                    }
                          }
                        , Cmd.none
                        )

                    else
                        ( model, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        FeaturedFetched (Ok channels) ->
            ( model, Task.perform (MaybeRefreshDiscover channels) Time.now )

        FeaturedFetched (Err _) ->
            ( model, Cmd.none )

        DiscoverFeedFetched rss result ->
            case ( model.discoverPending, model.library ) of
                ( Just { pending, buffer }, Ok lib ) ->
                    let
                        newBuffer =
                            case result of
                                Ok feed ->
                                    buffer
                                        ++ (feed.episodes
                                                |> Dict.values
                                                |> List.sortBy .index
                                                |> List.filter (not << .isShort)
                                                |> List.take 1
                                                |> List.map (\e -> { rss = rss, episode = enrichEpisodeWith feed.channel e })
                                           )

                                Err _ ->
                                    buffer

                        newPending =
                            Set.remove (Url.toString rss) pending
                    in
                    if Set.isEmpty newPending then
                        let
                            newDiscover =
                                if List.isEmpty newBuffer then
                                    lib.discover

                                else
                                    newBuffer

                            newLib =
                                { lib | discover = newDiscover }
                        in
                        ( { model
                            | library = Ok newLib
                            , discoverPending = Nothing
                          }
                        , librarySaving (libraryEncoder newLib)
                        )

                    else
                        ( { model | discoverPending = Just { pending = newPending, buffer = newBuffer } }
                        , Cmd.none
                        )

                _ ->
                    ( model, Cmd.none )

        MaybeRefreshDiscover channels now ->
            case model.library of
                Ok lib ->
                    let
                        nowMs =
                            Time.posixToMillis now

                        ttlMs =
                            10 * 60 * 1000

                        isStale =
                            case lib.discoverAt of
                                Nothing ->
                                    True

                                Just t ->
                                    nowMs - t > ttlMs
                    in
                    if not isStale || model.discoverPending /= Nothing then
                        ( model, Cmd.none )

                    else
                        let
                            shuffleScore s =
                                String.foldl (\ch acc -> modBy 1000003 (acc * 31 + Char.toCode ch)) nowMs s

                            targets =
                                channels
                                    |> List.filter (\c -> not (Dict.member (Url.toString c.rss) lib.channels))
                                    |> List.sortBy (\c -> shuffleScore (Url.toString c.rss))
                                    |> List.take 30

                            cmds =
                                targets
                                    |> List.map
                                        (\c ->
                                            fetchFeed c.rss (DiscoverFeedFetched c.rss)
                                        )

                            pendingUrls =
                                targets |> List.map (.rss >> Url.toString) |> Set.fromList

                            newLib =
                                { lib | discoverAt = Just nowMs }
                        in
                        if List.isEmpty cmds then
                            ( model, Cmd.none )

                        else
                            ( { model
                                | library = Ok newLib
                                , discoverPending = Just { pending = pendingUrls, buffer = [] }
                              }
                            , Cmd.batch (librarySaving (libraryEncoder newLib) :: cmds)
                            )

                _ ->
                    ( model, Cmd.none )

        LibraryChanged saved ->
            ( { model | library = decodeLibrary saved }, Cmd.none )

        LinkClicked (Browser.Internal url) ->
            ( model
            , Nav.pushUrl model.key (Url.toString url)
            )

        LinkClicked (Browser.External url) ->
            ( model
            , Nav.load url
            )

        TimeUpdated t ->
            ( { model | position = t }, Cmd.none )

        UrlChanged url ->
            let
                ( m, cmd ) =
                    route url { model | showHistory = False }
            in
            recordPlayback ( m, cmd )

        RefreshFeeds ->
            case model.library of
                Ok lib ->
                    let
                        rssUrls =
                            Dict.keys lib.channels

                        cmds =
                            Dict.toList lib.channels
                                |> List.map (\( key, c ) -> fetchFeed c.rss (RefreshFeedFetched key))
                    in
                    if List.isEmpty rssUrls then
                        ( model, Cmd.none )

                    else
                        ( { model | refreshing = Just (Set.fromList rssUrls) }
                        , Cmd.batch cmds
                        )

                _ ->
                    ( model, Cmd.none )

        RefreshFeedFetched rss result ->
            case ( model.library, model.refreshing ) of
                ( Ok lib, Just pending ) ->
                    let
                        newPending =
                            Set.remove rss pending

                        refreshDone =
                            Set.isEmpty newPending

                        updatedLib =
                            case result of
                                Ok feed ->
                                    refreshChannel rss feed lib

                                Err _ ->
                                    lib

                        ( next, playCmd ) =
                            recordPlayback
                                ( { model
                                    | library = Ok updatedLib
                                    , channel =
                                        case result of
                                            Ok feed ->
                                                refreshShownChannel model.episode rss feed model.channel

                                            Err _ ->
                                                model.channel
                                    , refreshing =
                                        if refreshDone then
                                            Nothing

                                        else
                                            Just newPending
                                  }
                                , Cmd.none
                                )
                    in
                    -- NOTE: Save once, after the last feed. Alternative: save after each feed. It serializes the whole library N times per refresh.
                    if refreshDone then
                        withLibrary identity next

                    else
                        ( next, playCmd )

                _ ->
                    ( model, Cmd.none )

        NoOp ->
            ( model, Cmd.none )

        ChannelRetrying ->
            case model.channel of
                Just ( rssUrl, _ ) ->
                    ( { model | channel = Just ( rssUrl, Loadable Nothing ) }
                    , fetchFeed rssUrl (FeedFetched rssUrl)
                    )

                Nothing ->
                    ( model, Cmd.none )

        PlayerFailed episodeId ->
            ( { model | playerError = Just episodeId }, Cmd.none )

        PlayerRetrying ->
            ( { model | playerError = Nothing }, Cmd.none )

        KeyPressed key ->
            case key of
                "j" ->
                    stepEpisode 1 model

                "k" ->
                    stepEpisode -1 model

                "/" ->
                    let
                        focusCmd =
                            Task.attempt (always NoOp)
                                (Process.sleep 0
                                    |> Task.andThen (\_ -> Browser.Dom.focus "search-input")
                                )
                    in
                    case model.search of
                        Nothing ->
                            ( model, Cmd.batch [ Nav.pushUrl model.key "/?q=", focusCmd ] )

                        Just _ ->
                            ( model, focusCmd )

                _ ->
                    ( model, Cmd.none )


refreshShownChannel : Maybe Id -> String -> Feed -> Maybe ( Url, Loadable Feed ) -> Maybe ( Url, Loadable Feed )
refreshShownChannel playing rss feed channel =
    case channel of
        Just ( url, Loadable (Just (Ok shown)) ) ->
            if Url.toString url == rss then
                let
                    fresh =
                        Dict.map (\_ -> enrichEpisodeWith feed.channel) feed.episodes

                    -- The playing episode takes its new index and keeps the rest: the player restarts when its src changes and closes when
                    -- the episode is gone.
                    kept =
                        shown.episodes
                            |> Dict.filter (\id _ -> playing == Just id)
                            |> Dict.map (\id ep -> { ep | index = Dict.get id fresh |> Maybe.map .index |> Maybe.withDefault ep.index })
                in
                Just ( url, Loadable (Just (Ok { shown | episodes = Dict.union kept fresh })) )

            else
                channel

        _ ->
            channel



-- NOTE: Unsubscribing also drops the channel's queued episodes, hand-queued ones included. Alternative: keep them. Auto-queued episodes of a dropped channel then fill My Feed.


unsubscribeChannel : String -> Library -> Library
unsubscribeChannel rss lib =
    { lib
        | channels = Dict.remove rss lib.channels
        , episodes = Dict.remove rss lib.episodes
        , queue = Dict.diff lib.queue (Dict.get rss lib.episodes |> Maybe.withDefault Dict.empty)
    }


refreshChannel : String -> Feed -> Library -> Library
refreshChannel rss feed lib =
    let
        enrichedFeedEpisodes =
            Dict.map (\_ ep -> enrichEpisodeWith feed.channel ep) feed.episodes

        existingEpisodes =
            Dict.get rss lib.episodes
                |> Maybe.withDefault Dict.empty

        -- A channel with no stored episodes (its first fetch failed, or the page closed before it landed) gets the first fetch's 3, not its whole back catalog.
        newEpisodes =
            if Dict.isEmpty existingEpisodes then
                recentThree enrichedFeedEpisodes

            else
                enrichedFeedEpisodes
                    |> Dict.filter
                        (\epId _ ->
                            not (Dict.member epId existingEpisodes)
                                && not (Set.member epId lib.watched)
                        )

        -- A queued live episode follows the feed: pending goes live, and an ended stream leaves.
        queued =
            lib.queue
                |> Dict.filter (\epId ep -> ep.live == Nothing || Dict.member epId enrichedFeedEpisodes || not (Dict.member epId existingEpisodes))
                |> Dict.map
                    (\epId ep ->
                        if ep.live == Nothing then
                            ep

                        else
                            Dict.get epId enrichedFeedEpisodes |> Maybe.withDefault ep
                    )
    in
    -- A late response for a channel unsubscribed mid-refresh must not bring its episodes back.
    if Dict.member rss lib.channels then
        { lib
            | episodes = Dict.insert rss enrichedFeedEpisodes lib.episodes
            , queue = Dict.union newEpisodes queued
        }

    else
        lib


recentThree : Dict String Episode -> Dict String Episode
recentThree episodes =
    episodes
        |> Dict.values
        |> List.sortBy .index
        |> List.take 3
        |> List.map (\ep -> ( ep.id, ep ))
        |> Dict.fromList



-- ROUTING


route : Url -> Model -> ( Model, Cmd Msg )
route url modelIn =
    let
        parsedQuery =
            P.parse
                (P.top
                    <?> Q.map3 (\q tag e -> { q = q, tag = tag, e = e })
                            (Q.string "q")
                            (Q.string "tag")
                            (Q.string "e")
                )
                { url | path = "/" }
                |> Maybe.withDefault { q = Nothing, tag = Nothing, e = Nothing }

        episodeId =
            parsedQuery.e

        model =
            { modelIn
                | position = 0
                , remix =
                    if url.path == "/remix" then
                        Just { link = Url.toString url, result = parseRemix url }

                    else
                        Nothing
                , playerError =
                    if modelIn.episode /= episodeId then
                        Nothing

                    else
                        modelIn.playerError
            }
    in
    case ( url.path, parsedQuery.q, parsedQuery.tag ) of
        -- Remix: /remix?src=...&t=90,150. The view reads model.remix; no episode plays, so none enters the history.
        ( "/remix", _, _ ) ->
            ( { model | search = Nothing, channel = Nothing, episode = Nothing, feedSnapshot = Nothing }
            , Cmd.none
            )

        ( "/history", _, _ ) ->
            ( { model
                | search = Nothing
                , channel = Nothing
                , episode = episodeId
                , feedSnapshot = Nothing
                , showHistory = True
              }
            , Cmd.none
            )

        -- Saved channels: /?tag=saved
        ( "/", Nothing, Just "saved" ) ->
            ( { model
                | search = Just { query = "tag:saved", results = Loadable (Just (Ok (Result.toMaybe model.library |> Maybe.map (.channels >> Dict.values) |> Maybe.withDefault []))) }
                , channel = Nothing
                , episode = episodeId
                , feedSnapshot = Nothing
              }
            , Cmd.none
            )

        -- Tag filter: /?tag={tag}
        ( "/", Nothing, Just tag ) ->
            ( { model
                | search = Just { query = "tag:" ++ tag, results = Loadable Nothing }
                , channel = Nothing
                , episode = episodeId
                , feedSnapshot = Nothing
              }
            , searchChannels ("tag:" ++ tag) (ChannelsFetched ("tag:" ++ tag))
            )

        -- Search mode: /?q=...
        ( "/", Just query, _ ) ->
            let
                -- SearchEditing and SearchSubmitting set the query before they change the URL, so their URL change fetches nothing.
                ( results, cmd ) =
                    case model.search of
                        Just s ->
                            if s.query == query then
                                ( s.results, Cmd.none )

                            else
                                startSearch query

                        Nothing ->
                            startSearch query
            in
            ( { model
                | search = Just { query = query, results = results }
                , channel = Nothing
                , episode = episodeId
                , feedSnapshot = Nothing
              }
            , cmd
            )

        -- My Feed: /
        ( "/", Nothing, _ ) ->
            let
                -- NOTE: Keep the snapshot while the URL stays on My Feed, so an episode that plays stays on the grid and in j/k order. Every other route clears it, so the next visit takes a new one. Alternative: take a new snapshot on each URL change. It drops the playing episode, because recordPlayback marks it watched.
                snapshot =
                    case model.feedSnapshot of
                        Just _ ->
                            model.feedSnapshot

                        Nothing ->
                            Result.toMaybe model.library |> Maybe.map (myFeedEpisodes Nothing model.refreshing)
            in
            ( { model
                | search = Nothing
                , channel = Nothing
                , episode = episodeId
                , feedSnapshot = snapshot
              }
            , Cmd.none
            )

        -- Channel view: /{rss}
        _ ->
            let
                channelModel =
                    { model | feedSnapshot = Nothing }

                rssEncoded =
                    String.dropLeft 1 url.path

                rss =
                    Url.percentDecode rssEncoded
                        |> Maybe.withDefault rssEncoded
            in
            case model.channel of
                Just ( currentRss, _ ) ->
                    if Url.toString currentRss == rss then
                        ( { channelModel | episode = episodeId }, Cmd.none )

                    else
                        loadChannel rss episodeId channelModel

                Nothing ->
                    loadChannel rss episodeId channelModel


loadChannel : String -> Maybe Id -> Model -> ( Model, Cmd Msg )
loadChannel rss episodeId model =
    case Url.fromString rss of
        Just rssUrl ->
            let
                -- A channel subscribed from search has no cached episodes, so it fetches like an unsubscribed one.
                cached =
                    Result.toMaybe model.library
                        |> Maybe.andThen
                            (\lib ->
                                Maybe.map2 Feed
                                    (Dict.get rss lib.channels)
                                    (Dict.get rss lib.episodes
                                        |> Maybe.andThen
                                            (\eps ->
                                                if Dict.isEmpty eps then
                                                    Nothing

                                                else
                                                    Just eps
                                            )
                                    )
                            )
            in
            case cached of
                Just feed ->
                    ( { model | channel = Just ( rssUrl, Loadable (Just (Ok feed)) ), search = Nothing, episode = episodeId }, Cmd.none )

                Nothing ->
                    ( { model | channel = Just ( rssUrl, Loadable Nothing ), search = Nothing, episode = episodeId }
                    , fetchFeed rssUrl (FeedFetched rssUrl)
                    )

        Nothing ->
            ( { model | channel = Nothing, episode = episodeId, search = Just { query = rss, results = Loadable (Just (Err ("Expected a feed URL in the path, like /" ++ Url.percentEncode "https://example.com/feed.xml" ++ ", received " ++ quoted rss ++ ". Search for the channel by name."))) } }, Cmd.none )



-- VIEW


view : Model -> Browser.Document Msg
view model =
    { title = documentTitle model
    , body =
        [ div [ class "rows", id "body" ]
            [ header [ class "cols" ]
                [ div [ class "cols" ] <|
                    List.intersperse (span [] [ text "/" ]) <|
                        List.concat
                            [ [ a [ href "/" ] [ text "telecasts" ] ]
                            , model.search
                                |> Maybe.map
                                    (\{ query } ->
                                        let
                                            label =
                                                if String.isEmpty query then
                                                    "Search"

                                                else if query == "tag:saved" then
                                                    "My Channels"

                                                else if String.startsWith "tag:" query then
                                                    query
                                                        |> String.dropLeft 4
                                                        |> String.replace "-" " "
                                                        |> String.words
                                                        |> List.map
                                                            (\w ->
                                                                String.toUpper (String.left 1 w) ++ String.dropLeft 1 w
                                                            )
                                                        |> String.join " "

                                                else
                                                    "\"" ++ query ++ "\""
                                        in
                                        [ a
                                            [ href
                                                (if query == "tag:saved" then
                                                    "/?tag=saved"

                                                 else
                                                    "/?q=" ++ Url.percentEncode query
                                                )
                                            ]
                                            [ text label ]
                                        ]
                                    )
                                |> Maybe.withDefault []
                            , model.channel
                                |> Maybe.andThen
                                    (\( rss, loadableFeed ) ->
                                        case loadableFeed of
                                            Loadable (Just (Ok feed)) ->
                                                Just
                                                    [ a [ href ("/" ++ Url.percentEncode (Url.toString rss)) ]
                                                        [ text feed.channel.title ]
                                                    ]

                                            _ ->
                                                Nothing
                                    )
                                |> Maybe.withDefault []
                            , if model.showHistory then
                                [ a [ href "/history" ] [ text "History" ] ]

                              else
                                []
                            , case ( model.search, model.channel, model.showHistory ) of
                                ( Nothing, Nothing, False ) ->
                                    [ a [ href "/" ] [ text "My Feed" ] ]

                                _ ->
                                    []
                            ]
                , div [ class "cols header-actions" ]
                    [ a [ href "/?tag=saved" ] [ text "My Channels" ]
                    , model.search
                        |> Maybe.map (\_ -> a [ href "/" ] [ text "Close" ])
                        |> Maybe.withDefault (a [ href "/?q=" ] [ text "Search" ])
                    ]
                ]
            , case ( model.remix, findSelectedEpisode model.episode model.channel model.library ) of
                ( Just remix, _ ) ->
                    viewRemix model.position remix

                ( Nothing, Just ( episode, maybeChannel ) ) ->
                    div [ class "rows", id "player-section" ]
                        [ if model.playerError == Just episode.id then
                            div [ class "cols player-error" ]
                                [ text "Couldn't play this file."
                                , div [ class "cols" ]
                                    [ button [ onClick PlayerRetrying ] [ text "retry" ]
                                    , a [ href (Url.toString episode.src), A.target "_blank", A.rel "noopener" ]
                                        [ text "open source" ]
                                    ]
                                ]

                          else
                            let
                                srcStr =
                                    Url.toString episode.src

                                isPeerTubeDownload =
                                    String.contains "/download/videos/" srcStr

                                peerTubeEmbedUrl =
                                    episode.id
                                        |> String.replace "/w/" "/videos/embed/"
                                        |> String.replace "/videos/watch/" "/videos/embed/"

                                path =
                                    String.toLower episode.src.path

                                onMediaError =
                                    Html.Events.on "error" (D.succeed (PlayerFailed episode.id))
                            in
                            if List.member (String.toLower episode.src.host) youtubeHosts then
                                iframe [ id "player", src srcStr, A.autoplay True, A.attribute "allow" "fullscreen; autoplay; encrypted-media; picture-in-picture", A.attribute "allowfullscreen" "true" ] []

                            else if isPeerTubeDownload && String.contains "/videos/embed/" peerTubeEmbedUrl then
                                iframe [ id "player", src peerTubeEmbedUrl, A.autoplay True, A.attribute "allowfullscreen" "true", A.attribute "sandbox" "allow-same-origin allow-scripts allow-popups allow-forms" ] []

                            else if String.endsWith ".mp3" path || String.endsWith ".m4a" path then
                                audio [ id "player", src srcStr, A.controls True, A.autoplay True, onMediaError, onTimeUpdate ] []

                            else
                                video [ id "player", src srcStr, A.controls True, A.autoplay True, onMediaError, onTimeUpdate ] []
                        , div [ id "player-info" ]
                            [ h2 [] [ viewLive episode.live, text episode.title ]
                            , case maybeChannel of
                                Just channel ->
                                    a [ href ("/" ++ Url.percentEncode (Url.toString channel.rss)) ]
                                        [ text channel.title ]

                                Nothing ->
                                    text ""
                            , a [ href (clipHref episode.src model.position) ] [ text "clip" ]
                            ]
                        ]

                ( Nothing, Nothing ) ->
                    text ""
            , if model.remix /= Nothing then
                text ""

              else if model.showHistory then
                viewHistory model

              else
                viewBody model
            ]
        ]
    }


viewBody : Model -> Html Msg
viewBody model =
    case ( model.search, model.channel ) of
        ( Just searchState, _ ) ->
            div [ class "rows", id "search" ]
                [ form [ class "cols", onSubmit SearchSubmitting ]
                    [ input
                        [ id "search-input"
                        , onInput SearchEditing
                        , value searchState.query
                        , A.placeholder "Search channels..."
                        ]
                        []
                    ]
                , div [ class "quick-tags" ]
                    (List.map viewTagLink discoverTags)
                , case searchState.results of
                    Loadable Nothing ->
                        div [ class "loading" ] []

                    Loadable (Just (Err err)) ->
                        viewError (Just SearchSubmitting) err

                    Loadable (Just (Ok channels)) ->
                        if List.isEmpty channels && String.length (String.trim searchState.query) < 2 then
                            text ""

                        else if List.isEmpty channels then
                            div [ class "empty-state" ]
                                [ text "No channels for "
                                , em [] [ text searchState.query ]
                                , text ". Try a broader term or a tag: filter."
                                ]

                        else
                            div [ class "autogrid" ]
                                (List.map (viewChannelCard (Result.toMaybe model.library)) channels)
                ]

        ( _, Just ( rss, loadableFeed ) ) ->
            div [ class "rows", id "channel" ]
                (case loadableFeed of
                    Loadable (Just (Ok feed)) ->
                        [ div [ class "rows channel-header" ]
                            [ div [ class "cols" ]
                                [ div [ class "thumb-wrapper" ]
                                    [ viewThumb "thumb" (channelThumbWithFallback feed.channel.thumb feed.episodes) ]
                                , div [ class "rows channel-header-info" ]
                                    [ h1 [] [ text feed.channel.title ]
                                    , div [ class "channel-header-meta" ] [ text (String.join " · " (List.filterMap identity [ feed.channel.author, channelEpisodeCount feed.channel.episodeCount feed.episodes |> Maybe.map (\c -> String.fromInt c ++ " episodes") ])) ]
                                    ]
                                , case model.library of
                                    Ok lib ->
                                        if Dict.member (Url.toString rss) lib.channels then
                                            button
                                                [ onClick (ChannelUnsubscribing (Url.toString rss)) ]
                                                [ text "unsubscribe" ]

                                        else
                                            button
                                                [ class "primary", onClick (ChannelSubscribing feed.channel) ]
                                                [ text "subscribe" ]

                                    _ ->
                                        text ""
                                ]
                            , p [] [ text feed.channel.description ]
                            , case feed.channel.categories of
                                Just cats ->
                                    div [ class "quick-tags" ]
                                        (List.map (\cat -> span [ class "tag" ] [ text cat ]) cats)

                                Nothing ->
                                    text ""
                            ]
                        , div [ class "autogrid" ]
                            (Dict.values feed.episodes
                                |> List.sortBy .index
                                |> List.map (viewEpisodeCard (Result.toMaybe model.library) (Just rss) False)
                            )
                        ]

                    Loadable Nothing ->
                        [ div [ class "loading" ] [] ]

                    Loadable (Just (Err err)) ->
                        [ viewError (Just ChannelRetrying) err ]
                )

        ( Nothing, Nothing ) ->
            div [ class "rows", id "my-feed" ]
                [ case model.library of
                    Err err ->
                        viewError Nothing err

                    Ok lib ->
                        let
                            episodesToShow =
                                myFeedEpisodes model.feedSnapshot model.refreshing lib

                            fillEpisodes =
                                lib.discover
                                    |> List.filter
                                        (\d ->
                                            not (Set.member d.episode.id lib.watched)
                                                && not (Dict.member d.episode.id lib.queue)
                                                && not (Dict.member (Url.toString d.rss) lib.channels)
                                        )
                                    |> List.take (max 0 (30 - List.length episodesToShow))

                            queueCards =
                                List.map (viewEpisodeCard (Just lib) Nothing True) episodesToShow

                            fillCards =
                                List.map
                                    (\d ->
                                        div [ class "episode-card-dimmed" ]
                                            [ viewEpisodeCard (Just lib) (Just d.rss) True d.episode ]
                                    )
                                    fillEpisodes
                        in
                        if List.isEmpty episodesToShow && List.isEmpty fillEpisodes then
                            if Dict.isEmpty lib.channels then
                                div [ class "empty-state" ]
                                    [ text "Subscribe to a channel to build your feed. Try "
                                    , a [ href "/?q=" ] [ text "search" ]
                                    , text "."
                                    ]

                            else
                                div [ class "empty-state" ] [ text "Finding episodes…" ]

                        else
                            div [ class "autogrid" ] (queueCards ++ fillCards)
                , div [ class "discover-more" ]
                    [ h3 [] [ text "Keep browsing" ]
                    , div [ class "quick-tags" ]
                        (List.map viewTagLink discoverTags)
                    ]
                ]


viewHistory : Model -> Html Msg
viewHistory model =
    div [ class "rows", id "history" ]
        [ case model.library of
            Err err ->
                viewError Nothing err

            Ok lib ->
                if List.isEmpty lib.watchHistory then
                    div [ class "empty-state" ] [ text "Play an episode to start your history." ]

                else
                    div [ class "autogrid" ] (List.map (viewEpisodeCard (Just lib) Nothing True) lib.watchHistory)
        ]


findSelectedEpisode : Maybe Id -> Maybe ( Url, Loadable Feed ) -> Result String Library -> Maybe ( Episode, Maybe Channel )
findSelectedEpisode maybeEpisode maybeChannel libraryL =
    case ( maybeEpisode, maybeChannel, libraryL ) of
        ( Just episodeId, Just ( _, Loadable (Just (Ok feed)) ), _ ) ->
            Dict.get episodeId feed.episodes
                |> Maybe.map (\ep -> ( ep, Just feed.channel ))

        ( Just episodeId, _, Ok lib ) ->
            case Dict.get episodeId lib.queue of
                Just ep ->
                    Just ( ep, Nothing )

                Nothing ->
                    case
                        Dict.foldl
                            (\rss eps acc ->
                                case acc of
                                    Just _ ->
                                        acc

                                    Nothing ->
                                        Dict.get episodeId eps
                                            |> Maybe.map (\ep -> ( ep, Dict.get rss lib.channels ))
                            )
                            Nothing
                            lib.episodes
                    of
                        Just found ->
                            Just found

                        Nothing ->
                            lib.watchHistory
                                |> List.filter (\e -> e.id == episodeId)
                                |> List.head
                                |> Maybe.map (\ep -> ( ep, Nothing ))

        _ ->
            Nothing


viewTagLink : ( String, String ) -> Html Msg
viewTagLink ( tag, label ) =
    a [ href ("/?tag=" ++ tag), class "tag" ] [ text label ]


viewLive : Maybe LiveStatus -> Html msg
viewLive status =
    case status of
        Just Live ->
            span [ class "live-label live" ] [ text "LIVE" ]

        Just Pending ->
            span [ class "live-label pending" ] [ text "UPCOMING" ]

        Nothing ->
            text ""


viewEpisodeCard : Maybe Library -> Maybe Url -> Bool -> Episode -> Html Msg
viewEpisodeCard maybeLib maybeRss showChannel episode =
    let
        episodePrefix =
            case ( episode.season, episode.episodeNum ) of
                ( Just s, Just e ) ->
                    "S" ++ String.fromInt s ++ " E" ++ String.fromInt e ++ " · "

                ( Nothing, Just e ) ->
                    "E" ++ String.fromInt e ++ " · "

                _ ->
                    ""
    in
    div [ class "episode-card" ]
        [ a [ href (episodeUrl maybeRss episode.id) ]
            [ div [ class "thumb-wrapper" ]
                [ viewThumb "thumb" (episodeThumbnail episode)
                , case episode.durationSeconds of
                    Just seconds ->
                        let
                            h =
                                seconds // 3600

                            m =
                                modBy 60 (seconds // 60)

                            s =
                                modBy 60 seconds

                            pad n =
                                if n < 10 then
                                    "0" ++ String.fromInt n

                                else
                                    String.fromInt n
                        in
                        span [ class "duration-badge" ]
                            [ text
                                (if h > 0 then
                                    String.fromInt h ++ ":" ++ pad m ++ ":" ++ pad s

                                 else
                                    String.fromInt m ++ ":" ++ pad s
                                )
                            ]

                    Nothing ->
                        text ""
                ]
            ]
        , div [ class "episode-info" ]
            [ a [ href (episodeUrl maybeRss episode.id), class "episode-title" ]
                [ viewLive episode.live, text (episodePrefix ++ episode.title) ]
            , div [ class "episode-meta-row" ]
                [ div [ class "episode-meta" ]
                    [ text
                        (String.join " · "
                            (List.filterMap identity
                                [ if showChannel then
                                    episode.channelTitle

                                  else
                                    Nothing
                                , Maybe.map displayDate episode.publishedAt
                                ]
                            )
                        )
                    ]
                , case maybeLib of
                    Just lib ->
                        if Set.member episode.id lib.watched then
                            text ""

                        else if Dict.member episode.id lib.queue then
                            button [ class "card-action active", onClick (EpisodeWatched episode.id), title "Mark as watched", A.attribute "aria-label" "Mark as watched" ] [ text "✓" ]

                        else
                            button [ class "card-action", onClick (EpisodeQueued episode), title "Add to queue", A.attribute "aria-label" "Add to queue" ] [ text "＋" ]

                    Nothing ->
                        text ""
                ]
            ]
        ]


{-| NOTE: Show the day as the feed states it, e.g. "3 Dec 2026", with no time and no timezone conversion. Alternative: convert to the
viewer's timezone. Elm has no RFC 822 parser, so that needs a JS port, and it moves the day only near midnight.
-}
displayDate : String -> String
displayDate raw =
    let
        months =
            [ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" ]

        day d =
            String.toInt d
                |> Maybe.andThen
                    (\n ->
                        if n >= 1 && n <= 31 then
                            Just (String.fromInt n)

                        else
                            Nothing
                    )

        year y =
            if String.length y == 4 && String.toInt y /= Nothing then
                Just y

            else
                Nothing

        join d m y =
            Maybe.map3 (\d_ m_ y_ -> d_ ++ " " ++ m_ ++ " " ++ y_) (day d) m (year y)

        -- RFC 822 makes the weekday optional: "Mon, 01 Jan 2024 12:00:00 GMT" or "01 Jan 2024 12:00:00 GMT".
        rfc822 words =
            case words of
                d :: m :: y :: _ ->
                    join d (List.filter ((==) m) months |> List.head) y

                _ ->
                    Nothing
    in
    (case String.split "-" (String.left 10 raw) of
        [ y, m, d ] ->
            join d
                (String.toInt m
                    |> Maybe.andThen
                        (\n ->
                            if n >= 1 then
                                List.head (List.drop (n - 1) months)

                            else
                                Nothing
                        )
                )
                y

        _ ->
            case String.words raw of
                w :: rest ->
                    if String.endsWith "," w then
                        rfc822 rest

                    else
                        rfc822 (w :: rest)

                [] ->
                    Nothing
    )
        |> Maybe.withDefault raw


viewThumb : String -> Maybe Url -> Html msg
viewThumb thumbClass maybeUrl =
    case maybeUrl of
        Just url ->
            img
                [ class thumbClass
                , src ("/proxy/thumb/" ++ Url.percentEncode (Url.toString url))
                , A.attribute "loading" "lazy"
                , A.attribute "decoding" "async"
                ]
                []

        Nothing ->
            text ""


viewChannelCard : Maybe Library -> Channel -> Html Msg
viewChannelCard maybeLib channel =
    let
        rss =
            Url.toString channel.rss

        libEpisodes =
            maybeLib
                |> Maybe.andThen (\lib -> Dict.get rss lib.episodes)
                |> Maybe.withDefault Dict.empty

        displayThumb =
            channelThumbWithFallback channel.thumb libEpisodes

        displayCount =
            channelEpisodeCount channel.episodeCount libEpisodes
    in
    div [ class "channel-card" ]
        [ a [ href ("/" ++ Url.percentEncode rss) ]
            [ div [ class "thumb-wrapper" ]
                [ viewThumb
                    (if Maybe.map (Url.toString >> String.contains "ytimg.com") displayThumb == Just True then
                        "thumb"

                     else
                        "thumb logo"
                    )
                    displayThumb
                ]
            ]
        , div [ class "channel-info" ]
            [ div [ class "channel-title-row" ]
                [ case maybeLib of
                    Nothing ->
                        text ""

                    Just lib ->
                        if Dict.member rss lib.channels then
                            button [ class "card-action active", onClick (ChannelUnsubscribing rss), title "Unsubscribe", A.attribute "aria-label" "Unsubscribe" ] [ text "✓" ]

                        else
                            button [ class "card-action", onClick (ChannelSubscribing channel), title "Subscribe", A.attribute "aria-label" "Subscribe" ] [ text "＋" ]
                , a [ href ("/" ++ Url.percentEncode rss), class "channel-title" ] [ text channel.title ]
                ]
            , case channel.author of
                Just author ->
                    if author == channel.title then
                        text ""

                    else
                        div [ class "channel-meta" ] [ text author ]

                Nothing ->
                    text ""
            , case displayCount of
                Just count ->
                    div [ class "channel-meta" ] [ text (String.fromInt count ++ " episodes") ]

                Nothing ->
                    text ""
            ]
        ]


channelEpisodeCount : Maybe Int -> Dict String Episode -> Maybe Int
channelEpisodeCount declared episodes =
    case declared of
        Just c ->
            Just c

        Nothing ->
            let
                n =
                    Dict.size episodes
            in
            if n > 0 then
                Just n

            else
                Nothing


channelThumbWithFallback : Maybe Url -> Dict String Episode -> Maybe Url
channelThumbWithFallback channelThumb episodes =
    case channelThumb of
        Just _ ->
            channelThumb

        Nothing ->
            let
                ( shorts, others ) =
                    List.partition .isShort (Dict.values episodes)
            in
            List.head (List.filterMap episodeThumbnail (others ++ shorts))


documentTitle : Model -> String
documentTitle model =
    let
        playingPrefix =
            case findSelectedEpisode model.episode model.channel model.library of
                Just ( ep, _ ) ->
                    "▸ " ++ ep.title ++ " — "

                Nothing ->
                    ""

        context =
            if model.showHistory then
                "History"

            else
                case ( model.search, model.channel ) of
                    ( _, Just ( _, Loadable (Just (Ok feed)) ) ) ->
                        feed.channel.title

                    ( Just { query }, _ ) ->
                        if String.isEmpty query then
                            "Telecasts"

                        else if query == "tag:saved" then
                            "My Channels"

                        else if String.startsWith "tag:" query then
                            String.dropLeft 4 query

                        else
                            "Search: " ++ query

                    _ ->
                        "Telecasts"
    in
    playingPrefix ++ context


viewError : Maybe msg -> String -> Html msg
viewError retryMsg err =
    div [ class "cols error" ]
        (text err
            :: (case retryMsg of
                    Just msg ->
                        [ button [ onClick msg ] [ text "retry" ] ]

                    Nothing ->
                        []
               )
        )


discoverTags : List ( String, String )
discoverTags =
    [ ( "lectures", "Lectures" )
    , ( "conferences", "Conferences" )
    , ( "systems", "Systems" )
    , ( "creative-coding", "Creative Coding" )
    , ( "math", "Math" )
    , ( "physics", "Physics" )
    , ( "chemistry", "Chemistry" )
    , ( "engineering", "Engineering" )
    , ( "electronics", "Electronics" )
    , ( "makers", "Makers" )
    , ( "woodworking", "Woodworking" )
    , ( "restoration", "Restoration" )
    , ( "music-theory", "Music Theory" )
    , ( "music-production", "Production" )
    , ( "synthesizers", "Synthesizers" )
    , ( "musicians", "Musicians" )
    , ( "film-essays", "Film Essays" )
    , ( "game-design", "Game Design" )
    , ( "game-essays", "Game Essays" )
    , ( "video-essays", "Video Essays" )
    , ( "anime", "Anime" )
    , ( "urbanism", "Urbanism" )
    , ( "architecture", "Architecture" )
    , ( "gardening", "Gardening" )
    , ( "cooking", "Cooking" )
    , ( "coffee", "Coffee" )
    , ( "tiny-living", "Tiny Living" )
    , ( "retro-tech", "Retro Tech" )
    , ( "speedrunning", "Speedrunning" )
    , ( "ttrpg", "TTRPG" )
    , ( "comedy", "Comedy" )
    , ( "vtubers", "VTubers" )
    ]



-- ERROR HANDLING


type FeedFetchError
    = Busy String
    | Failed String


feedResponse : Http.Response String -> Result FeedFetchError String
feedResponse res =
    case res of
        Http.GoodStatus_ _ body ->
            Ok body

        Http.BadStatus_ meta body ->
            if meta.statusCode == 503 then
                -- Cloudflare also answers 503, with an HTML page, while telecast-web restarts. That retry helps too, but its page is no message.
                if String.startsWith "Busy" body then
                    Err (Busy body)

                else
                    Err (Busy "Server error: 503")

            else
                Err (Failed ("Server error " ++ String.fromInt meta.statusCode ++ ": " ++ body))

        Http.BadUrl_ url ->
            Err (Failed ("Expected a request URL that the browser accepts, received " ++ quoted url ++ ". This is a bug in telecast. Report the URL."))

        Http.Timeout_ ->
            Err (Failed "Expected the server to answer before the timeout, received no answer. Check your connection, then retry.")

        Http.NetworkError_ ->
            Err (Failed "Expected to reach the server, received a network error. Check your connection, then retry.")


fetchFeed : Url -> (Result String Feed -> msg) -> Cmd msg
fetchFeed rss toMsg =
    let
        get =
            Http.task
                { method = "GET"
                , headers = []
                , url = "/proxy/rss/" ++ Url.percentEncode (Url.toString rss)
                , body = Http.emptyBody

                -- The proxy gives up on an upstream after 15 s, so 60 s means the proxy or the network hangs.
                , timeout = Just 60000
                , resolver = Http.stringResolver feedResponse
                }
    in
    get
        -- REVIEW: The proxy answers 503 Busy when its memory budget is full, so retry once after 3 s, then show the Busy body, which says
        -- what is loading. Alternative: retry until it loads. A server that stays full would then take a request every 3 s per feed.
        |> Task.onError
            (\err ->
                case err of
                    Busy _ ->
                        -- A refresh starts many feeds at once. A per-URL offset of 0 to 2 s keeps their retries from landing together.
                        Process.sleep (toFloat (3000 + String.foldl (\c h -> modBy 2000 (h * 31 + Char.toCode c)) 0 (Url.toString rss)))
                            |> Task.andThen (\_ -> get)

                    Failed _ ->
                        Task.fail err
            )
        |> Task.attempt
            (Result.mapError
                (\err ->
                    case err of
                        Busy body ->
                            body

                        Failed e ->
                            e
                )
                >> Result.andThen (X.run (feedDecoder rss))
                >> toMsg
            )



-- HELPERS


startSearch : String -> ( Loadable (List Channel), Cmd Msg )
startSearch query =
    if String.isEmpty (String.trim query) then
        -- /search answers 400 to an empty query.
        ( Loadable (Just (Ok [])), Cmd.none )

    else if
        not (String.startsWith "tag:" query)
            && not (String.contains " " query)
            && (String.contains "://" query || String.startsWith "www." query)
    then
        let
            stripped =
                if String.startsWith "http://" query then
                    "https://" ++ String.dropLeft 7 query

                else if String.startsWith "https://" query then
                    query

                else
                    "https://" ++ query

            normalized =
                case String.split "youtube.com/channel/" stripped of
                    [ _, rest ] ->
                        let
                            channelId =
                                rest |> String.split "/" |> List.head |> Maybe.withDefault "" |> String.split "?" |> List.head |> Maybe.withDefault ""
                        in
                        if String.isEmpty channelId then
                            stripped

                        else
                            "https://www.youtube.com/feeds/videos.xml?channel_id=" ++ channelId

                    _ ->
                        stripped
        in
        case Url.fromString normalized of
            Just rssUrl ->
                ( Loadable Nothing, fetchFeed rssUrl (SearchUrlFetched query) )

            Nothing ->
                ( Loadable (Just (Err ("Expected a feed URL like https://example.com/feed.xml, received " ++ quoted query ++ ". Fix the URL, or search by name.")))
                , Cmd.none
                )

    else
        ( Loadable Nothing, searchChannels query (ChannelsFetched query) )


searchResponse : Http.Response String -> Result String (List Channel)
searchResponse res =
    case feedResponse res of
        Ok body ->
            D.decodeString (D.list channelDecoder) body
                |> Result.mapError (\e -> "Data error: " ++ D.errorToString e)

        Err (Busy e) ->
            Err e

        Err (Failed e) ->
            Err e


searchChannels : String -> (Result String (List Channel) -> Msg) -> Cmd Msg
searchChannels query toMsg =
    Http.request
        { method = "GET"
        , headers = []
        , url = "/search?q=" ++ Url.percentEncode query
        , body = Http.emptyBody
        , expect = Http.expectStringResponse toMsg searchResponse

        -- NOTE: 15 s, so a hung server or network ends the spinner with an error. Alternative: no timeout, as Http.get has. The spinner then never ends.
        , timeout = Just 15000
        , tracker = Nothing
        }


episodeThumbnail : Episode -> Maybe Url
episodeThumbnail episode =
    case episode.thumb of
        Just url ->
            Just url

        Nothing ->
            episode.coverArt


hasShortTag : String -> Bool
hasShortTag text =
    List.any (\tag -> String.contains tag (String.toLower text)) [ "#short", "#learnwithshorts" ]


enrichEpisodeWith : Channel -> Episode -> Episode
enrichEpisodeWith channel ep =
    { ep | channelTitle = Just channel.title }


episodeUrl : Maybe Url -> Id -> String
episodeUrl maybeRss id =
    case maybeRss of
        Just rss ->
            "/" ++ Url.percentEncode (Url.toString rss) ++ "?e=" ++ Url.percentEncode id

        Nothing ->
            "/?e=" ++ Url.percentEncode id


recordPlayback : ( Model, Cmd Msg ) -> ( Model, Cmd Msg )
recordPlayback ( model, cmd ) =
    case ( findSelectedEpisode model.episode model.channel model.library, model.library ) of
        ( Just ( episode, _ ), Ok lib ) ->
            let
                withoutDup =
                    List.filter (\e -> e.id /= episode.id) lib.watchHistory

                -- NOTE: History drops the live status, because nothing updates a stored entry after the stream ends. Alternative: refresh history entries from the feed. An ended item leaves the feed, so there is nothing to read.
                newHistory =
                    ({ episode | live = Nothing } :: withoutDup) |> List.take 50

                newLib =
                    { lib | watchHistory = newHistory, watched = Set.insert episode.id lib.watched }
            in
            if List.head lib.watchHistory |> Maybe.map .id |> (==) (Just episode.id) then
                ( model, cmd )

            else
                ( { model | library = Ok newLib }
                , Cmd.batch [ cmd, librarySaving (libraryEncoder newLib) ]
                )

        _ ->
            ( model, cmd )


withLibrary : (Library -> Library) -> Model -> ( Model, Cmd Msg )
withLibrary fn model =
    case model.library of
        Ok lib ->
            let
                newLib =
                    fn lib
            in
            ( { model | library = Ok newLib }
            , librarySaving (libraryEncoder newLib)
            )

        _ ->
            ( model, Cmd.none )


myFeedEpisodes : Maybe (List Episode) -> Maybe (Set String) -> Library -> List Episode
myFeedEpisodes feedSnapshot refreshing lib =
    case feedSnapshot of
        Just snap ->
            let
                snapIds =
                    snap |> List.map .id |> Set.fromList

                newQueueItems =
                    if refreshing == Nothing then
                        lib.queue
                            |> Dict.values
                            |> List.filter (\ep -> not (Set.member ep.id snapIds) && not (Set.member ep.id lib.watched))

                    else
                        []
            in
            newQueueItems ++ snap

        Nothing ->
            lib.queue |> Dict.values |> List.filter (\ep -> not (Set.member ep.id lib.watched))


navigableEpisodeIds : Maybe ( Url, Loadable Feed ) -> Maybe SearchState -> Maybe (List Episode) -> Maybe (Set String) -> Result String Library -> ( List Id, Maybe Url )
navigableEpisodeIds maybeChannel maybeSearch feedSnapshot refreshing libraryL =
    case maybeChannel of
        Just ( rssUrl, Loadable (Just (Ok feed)) ) ->
            ( feed.episodes |> Dict.values |> List.sortBy .index |> List.map .id, Just rssUrl )

        Nothing ->
            case ( maybeSearch, libraryL ) of
                ( Nothing, Ok lib ) ->
                    ( myFeedEpisodes feedSnapshot refreshing lib |> List.map .id, Nothing )

                _ ->
                    ( [], Nothing )

        _ ->
            ( [], Nothing )


stepEpisode : Int -> Model -> ( Model, Cmd Msg )
stepEpisode delta model =
    let
        ( ids, maybeRss ) =
            navigableEpisodeIds model.channel model.search model.feedSnapshot model.refreshing model.library
    in
    if model.showHistory || model.remix /= Nothing || (delta < 0 && model.episode == Nothing) then
        ( model, Cmd.none )

    else
        let
            currentIdx =
                ids
                    |> List.indexedMap Tuple.pair
                    |> List.filter (\( _, id ) -> Just id == model.episode)
                    |> List.head
                    |> Maybe.map Tuple.first
                    |> Maybe.withDefault -1

            nextIdx =
                clamp 0 (List.length ids - 1) (currentIdx + delta)
        in
        case ids |> List.drop nextIdx |> List.head of
            Just id ->
                if Just id == model.episode then
                    ( model, Cmd.none )

                else
                    ( model, Nav.pushUrl model.key (episodeUrl maybeRss id) )

            Nothing ->
                ( model, Cmd.none )



-- DECODERS


libraryDecoder : D.Decoder Library
libraryDecoder =
    D.succeed Library
        |> D.required "channels" (D.dict channelDecoder)
        |> D.required "episodes" (D.dict (D.dict episodeDecoder))
        |> D.optional "queue" (D.dict episodeDecoder) Dict.empty
        |> D.optional "watched" (D.list D.string |> D.map Set.fromList) Set.empty
        |> D.optional "watchHistory" (D.list (D.map (\ep -> { ep | live = Nothing }) episodeDecoder)) []
        |> D.optional "discover"
            (D.list
                (D.map2 DiscoverEpisode
                    (D.field "rss" urlDecoder)
                    (D.field "episode" episodeDecoder)
                )
            )
            []
        |> D.optional "discoverAt" (D.maybe D.int) Nothing


channelDecoder : D.Decoder Channel
channelDecoder =
    D.succeed Channel
        |> D.required "title" D.string
        |> D.optional "description" D.string ""
        |> D.custom
            (D.map2
                (\thumb episodeThumb ->
                    case thumb of
                        Just _ ->
                            thumb

                        Nothing ->
                            episodeThumb
                )
                (D.field "thumb" (D.maybe urlDecoder))
                (D.maybe (D.field "episode_thumb" urlDecoder))
            )
        |> D.required "rss" urlDecoder
        |> D.optional "author" (D.maybe D.string) Nothing
        |> D.optional "episode_count" (D.maybe D.int) Nothing
        |> D.optional "categories" (D.maybe (D.list D.string)) Nothing


episodeDecoder : D.Decoder Episode
episodeDecoder =
    D.succeed Episode
        |> D.required "id" D.string
        |> D.required "title" D.string
        |> D.optional "thumb" (D.maybe urlDecoder) Nothing
        |> D.optional "coverArt" (D.maybe urlDecoder) Nothing
        |> D.required "src" urlDecoder
        |> D.optional "index" D.int 0
        |> D.optional "durationSeconds" (D.maybe D.int) Nothing
        |> D.optional "publishedAt" (D.maybe D.string) Nothing
        |> D.optional "season" (D.maybe D.int) Nothing
        |> D.optional "episodeNum" (D.maybe D.int) Nothing
        |> D.optional "channelTitle" (D.maybe D.string) Nothing
        |> D.optional "isShort" D.bool False
        |> D.optional "live" (D.map liveStatusFromString D.string) Nothing


urlDecoder : D.Decoder Url
urlDecoder =
    D.string
        |> D.andThen
            (\s ->
                case Url.fromString s of
                    Just u ->
                        D.succeed u

                    Nothing ->
                        D.fail "Invalid URL"
            )



-- ENCODERS


encodeMaybe : (a -> E.Value) -> Maybe a -> E.Value
encodeMaybe encode m =
    Maybe.map encode m |> Maybe.withDefault E.null


libraryEncoder : Library -> E.Value
libraryEncoder lib =
    E.object
        [ ( "channels", E.dict identity channelEncoder lib.channels )
        , ( "episodes", E.dict identity (E.dict identity episodeEncoder) lib.episodes )
        , ( "queue", E.dict identity episodeEncoder lib.queue )
        , ( "watched", lib.watched |> Set.toList |> E.list E.string )
        , ( "watchHistory", lib.watchHistory |> E.list episodeEncoder )
        , ( "discover"
          , E.list
                (\d ->
                    E.object
                        [ ( "rss", E.string (Url.toString d.rss) )
                        , ( "episode", episodeEncoder d.episode )
                        ]
                )
                lib.discover
          )
        , ( "discoverAt", encodeMaybe E.int lib.discoverAt )
        ]


channelEncoder : Channel -> E.Value
channelEncoder channel =
    E.object
        [ ( "title", E.string channel.title )
        , ( "description", E.string channel.description )
        , ( "thumb", encodeMaybe (Url.toString >> E.string) channel.thumb )
        , ( "rss", E.string (Url.toString channel.rss) )
        , ( "author", encodeMaybe E.string channel.author )
        , ( "episode_count", encodeMaybe E.int channel.episodeCount )
        , ( "categories", encodeMaybe (E.list E.string) channel.categories )
        ]


episodeEncoder : Episode -> E.Value
episodeEncoder episode =
    E.object
        [ ( "id", E.string episode.id )
        , ( "title", E.string episode.title )
        , ( "thumb", encodeMaybe (Url.toString >> E.string) episode.thumb )
        , ( "coverArt", encodeMaybe (Url.toString >> E.string) episode.coverArt )
        , ( "src", E.string (Url.toString episode.src) )
        , ( "index", E.int episode.index )
        , ( "durationSeconds", encodeMaybe E.int episode.durationSeconds )
        , ( "publishedAt", encodeMaybe E.string episode.publishedAt )
        , ( "season", encodeMaybe E.int episode.season )
        , ( "episodeNum", encodeMaybe E.int episode.episodeNum )
        , ( "channelTitle", encodeMaybe E.string episode.channelTitle )
        , ( "isShort", E.bool episode.isShort )
        , ( "live"
          , encodeMaybe
                (\status ->
                    case status of
                        Pending ->
                            E.string "pending"

                        Live ->
                            E.string "live"
                )
                episode.live
          )
        ]



-- XML


urlDecoder_ : String -> X.Decoder Url
urlDecoder_ str =
    let
        trimmed =
            String.trim str
    in
    case List.filterMap Url.fromString [ trimmed, "https://" ++ trimmed ] of
        url :: _ ->
            X.succeed url

        [] ->
            X.fail ("Invalid URL:" ++ str)


feedDecoder : Url -> X.Decoder Feed
feedDecoder rss =
    -- RSS 1.0 (<rdf:RDF>) puts its items beside the channel.
    -- REVIEW: A feed with root <item>s decodes as RSS 1.0 only, so a bad item is an error. Alternative: one more oneOf branch. Its failure
    -- falls through to RSS 2.0, which finds no items and shows an empty feed.
    X.path [ "item" ] (X.list (X.succeed ()))
        |> X.andThen
            (\rootItems ->
                if List.isEmpty rootItems then
                    X.oneOf
                        [ youtubeFormatDecoder rss
                        , rssDecoder rss [ "channel", "item" ] (X.oneOf [ podcastItemDecoder, standardItemDecoder ])
                        ]

                else
                    rssDecoder rss [ "item" ] standardItemDecoder
            )


youtubeFormatDecoder : Url -> X.Decoder Feed
youtubeFormatDecoder rss =
    X.map2 Feed
        -- A UULF uploads playlist has the title "Videos", so its author names the channel, as in functions/_shared/rss.ts.
        (X.succeed
            (\playlist title author ->
                mkChannel rss
                    (if String.startsWith "UU" playlist && author /= "" then
                        author

                     else
                        title
                    )
                    ""
                    Nothing
            )
            |> X.optionalPath [ "yt:playlistId" ] (X.single X.string) ""
            |> X.requiredPath [ "title" ] (X.single X.string)
            |> X.optionalPath [ "author", "name" ] (X.single X.string) ""
        )
        (X.path [ "entry" ]
            (X.list (X.oneOf [ youtubeEntryDecoder, atomEntryDecoder ]))
            |> X.map makeEpisodeDict
        )


youtubeEntryDecoder : X.Decoder Episode
youtubeEntryDecoder =
    X.map3
        (\( ( id, title, thumb ), ( src, desc ) ) maybePubDate isShortLink ->
            { id = id
            , title = title
            , thumb = thumb
            , coverArt = Nothing -- YouTube doesn't have separate cover art
            , src = src
            , index = 0
            , durationSeconds = Nothing
            , publishedAt = maybePubDate
            , season = Nothing
            , episodeNum = Nothing
            , channelTitle = Nothing
            , isShort = isShortLink || hasShortTag (title ++ " " ++ desc)
            , live = Nothing
            }
        )
        (X.succeed (\a b c d e -> ( ( a, b, c ), ( d, e ) ))
            |> X.requiredPath [ "id" ] (X.single X.string)
            |> X.requiredPath [ "title" ] (X.single X.string)
            |> X.possiblePath [ "media:group", "media:thumbnail" ]
                (X.single (X.stringAttr "url" |> X.andThen urlDecoder_))
            |> X.requiredPath [ "yt:videoId" ]
                (X.single
                    (X.string
                        |> X.map (\videoId -> "https://www.youtube.com/embed/" ++ videoId)
                        |> X.andThen urlDecoder_
                    )
                )
            |> X.optionalPath [ "media:group", "media:description" ] (X.single X.string) ""
        )
        (X.maybe (X.path [ "published" ] (X.single X.string)))
        (X.succeed identity
            |> X.optionalPath [ "link" ]
                (X.single (X.stringAttr "href" |> X.map (String.contains "/shorts/")))
                False
        )


atomEntryDecoder : X.Decoder Episode
atomEntryDecoder =
    X.map4
        (\id title links maybePubDate ->
            let
                hrefs rels =
                    links |> List.filter (\( rel, _ ) -> List.member rel rels) |> List.map Tuple.second
            in
            -- The enclosure is the media file. Without one, the entry's page stands in, as in standardItemDecoder.
            case hrefs [ Just "enclosure" ] ++ hrefs [ Nothing, Just "alternate" ] of
                href :: _ ->
                    urlDecoder_ href
                        |> X.map
                            (\src ->
                                { id = id
                                , title = title
                                , thumb = Nothing
                                , coverArt = Nothing
                                , src = src
                                , index = 0
                                , durationSeconds = Nothing
                                , publishedAt = maybePubDate
                                , season = Nothing
                                , episodeNum = Nothing
                                , channelTitle = Nothing
                                , isShort = hasShortTag title
                                , live = Nothing
                                }
                            )

                [] ->
                    X.fail ("Expected Atom entry " ++ id ++ " to have an enclosure or alternate link, received none.")
        )
        (X.path [ "id" ] (X.single X.string))
        (X.path [ "title" ] (X.single X.string))
        (X.path [ "link" ] (X.list (X.map2 Tuple.pair (X.maybe (X.stringAttr "rel")) (X.stringAttr "href"))))
        (X.maybe (X.path [ "published" ] (X.single X.string)))
        |> X.andThen identity


rssDecoder : Url -> List String -> X.Decoder Episode -> X.Decoder Feed
rssDecoder rss itemPath itemDecoder =
    X.map3
        (\channel liveMaybes items ->
            let
                live =
                    List.filterMap identity liveMaybes
            in
            -- A stream that also appears as a regular item keeps its live entry.
            Feed channel (makeEpisodeDict (live ++ List.filter (\item -> not (List.any (\l -> l.id == item.id) live)) items))
        )
        (X.succeed (mkChannel rss)
            |> X.requiredPath [ "channel", "title" ] (X.single X.string)
            |> X.optionalPath [ "channel", "description" ] (X.single X.string) ""
            |> X.possiblePath [ "channel", "image", "url" ] (X.single (X.string |> X.andThen urlDecoder_))
        )
        (X.path [ "channel", "podcast:liveItem" ] (X.list liveItemDecoder))
        (X.path itemPath (X.list itemDecoder))


liveStatusFromString : String -> Maybe LiveStatus
liveStatusFromString s =
    case s of
        "pending" ->
            Just Pending

        "live" ->
            Just Live

        _ ->
            Nothing


liveItemDecoder : X.Decoder (Maybe Episode)
liveItemDecoder =
    -- REVIEW: Live HLS streams play natively, in the plain video branch of the player: Safari and iOS play them, and other browsers show
    -- the media error. Alternative: hls.js from a CDN. It adds an untested script loader to index.html, and three break rounds found races in it.
    -- Read the status first: an ended item may lack an enclosure, and it must not fail the feed.
    -- REVIEW: A pending or live item without a usable enclosure drops out, like an ended one. Alternative: fail the feed. One bad stream then hides every episode.
    X.maybe (X.stringAttr "status")
        |> X.andThen
            (\status ->
                case status |> Maybe.andThen liveStatusFromString of
                    Nothing ->
                        X.succeed Nothing

                    Just s ->
                        X.map2 (\ep start -> ep |> Maybe.map (\e -> { e | live = Just s, publishedAt = start }))
                            (X.maybe podcastItemDecoder)
                            (X.maybe (X.stringAttr "start"))
            )


podcastItemDecoder : X.Decoder Episode
podcastItemDecoder =
    itemDecoderWith
        { coverArtPath = [ "itunes:image" ]
        , coverArtString = X.stringAttr "href"
        , srcPath = [ "enclosure" ]
        , srcString = X.stringAttr "url"
        }


mkChannel : Url -> String -> String -> Maybe Url -> Channel
mkChannel rss title description thumb =
    { title = title
    , description = description
    , thumb = thumb
    , rss = rss
    , author = Nothing
    , episodeCount = Nothing
    , categories = Nothing
    }


standardItemDecoder : X.Decoder Episode
standardItemDecoder =
    itemDecoderWith
        { coverArtPath = [ "image", "url" ]
        , coverArtString = X.string
        , srcPath = [ "link" ]
        , srcString = X.string
        }


itemDecoderWith :
    { coverArtPath : List String
    , coverArtString : X.Decoder String
    , srcPath : List String
    , srcString : X.Decoder String
    }
    -> X.Decoder Episode
itemDecoderWith { coverArtPath, coverArtString, srcPath, srcString } =
    let
        buildEpisode ( ( id, title, thumb ), ( coverArt, src, desc ) ) maybeDuration maybePubDate ( maybeSeason, maybeEpNum ) =
            { id = id
            , title = title
            , thumb = thumb
            , coverArt = coverArt
            , src = src
            , index = 0
            , durationSeconds = maybeDuration
            , publishedAt = maybePubDate
            , season = Maybe.andThen identity maybeSeason
            , episodeNum = Maybe.andThen identity maybeEpNum
            , channelTitle = Nothing
            , isShort = hasShortTag (title ++ " " ++ desc)
            , live = Nothing
            }

        durationDecoder =
            X.maybe (X.path [ "itunes:duration" ] (X.single (X.string |> X.map parseDuration)))
                |> X.map (Maybe.andThen identity)

        pubDateDecoder =
            X.maybe (X.path [ "pubDate" ] (X.single X.string))

        seasonEpisodeDecoder =
            X.succeed Tuple.pair
                |> X.possiblePath [ "itunes:season" ] (X.single (X.string |> X.map (String.trim >> String.toInt)))
                |> X.possiblePath [ "itunes:episode" ] (X.single (X.string |> X.map (String.trim >> String.toInt)))

        coreFieldsWithId idPath idDecoder_ =
            X.succeed (\a b c d e f -> ( ( a, b, c ), ( d, e, f ) ))
                |> X.requiredPath idPath (X.single idDecoder_)
                |> X.optionalPath [ "title" ] (X.single X.string) ""
                |> X.possiblePath [ "media:thumbnail" ] (X.single (X.stringAttr "url" |> X.andThen urlDecoder_))
                |> X.possiblePath coverArtPath (X.single (coverArtString |> X.andThen urlDecoder_))
                |> X.requiredPath srcPath (X.single (srcString |> X.andThen urlDecoder_))
                |> X.optionalPath [ "description" ] (X.single X.string) ""
    in
    X.map4 buildEpisode
        (X.oneOf [ coreFieldsWithId [ "guid" ] X.string, coreFieldsWithId srcPath srcString ])
        durationDecoder
        pubDateDecoder
        seasonEpisodeDecoder


parseDuration : String -> Maybe Int
parseDuration str =
    case String.split ":" (String.trim str) |> List.map String.toInt of
        [ Just h, Just m, Just s ] ->
            Just (h * 3600 + m * 60 + s)

        [ Just m, Just s ] ->
            Just (m * 60 + s)

        [ Just s ] ->
            Just s

        _ ->
            Nothing


makeEpisodeDict : List Episode -> Dict Id Episode
makeEpisodeDict episodes =
    episodes
        |> List.indexedMap
            (\i ep ->
                ( ep.id
                , { ep
                    | index = i
                    , title =
                        if String.isEmpty (String.trim ep.title) then
                            "Untitled"

                        else
                            ep.title
                  }
                )
            )
        |> Dict.fromList



-- REMIX
-- REVIEW: A remix is a URL that the player applies, not a rendered file. Alternative: render each remix with ffmpeg on pc. It costs CPU and storage per remix, and visitors choose the input.


type alias Remix =
    { src : Source
    , start : Float
    , end : Float
    , filter : Maybe Filter
    , notes : List Note
    }



-- REVIEW: The decoder builds each YouTube url from an exact host and a checked video id, so only the link's query reaches the iframe, and only on that host. Alternative: keep the parsed Url and test its host. Elm parses the host loosely, and a backslash made "evil.com\\.youtube.com" pass.


type Source
    = YoutubeEmbed Url
    | Audio Url
    | Video Url


type alias Note =
    { at : Float
    , text : String
    }



-- REVIEW: The filter list is fixed and each name maps to a CSS class in style.css (`filter-<name>`). Alternative: accept any CSS `filter` string. It lets a link inject arbitrary CSS values and needs escaping.


type Filter
    = Grayscale
    | Sepia
    | Invert
    | Blur
    | Contrast
    | Saturate


allFilters : List Filter
allFilters =
    [ Grayscale, Sepia, Invert, Blur, Contrast, Saturate ]


filterName : Filter -> String
filterName f =
    case f of
        Grayscale ->
            "grayscale"

        Sepia ->
            "sepia"

        Invert ->
            "invert"

        Blur ->
            "blur"

        Contrast ->
            "contrast"

        Saturate ->
            "saturate"


noteSeconds : Float
noteSeconds =
    5



-- REVIEW: The remix query is split by hand, not with Url.Parser.Query. That parser silently drops a parameter whose value has a bad percent escape or a second "=", and it turns a repeated single-value parameter into Nothing. Alternative: keep it. A shared link would then lose a note or filter with no error.


remixParams : Url -> Result String (Dict String (List String))
remixParams url =
    let
        decode s =
            Url.percentDecode (String.replace "+" " " s)

        add seg acc =
            let
                ( rawKey, rawValue ) =
                    case String.indexes "=" seg of
                        i :: _ ->
                            ( String.left i seg, String.dropLeft (i + 1) seg )

                        [] ->
                            ( seg, "" )
            in
            case ( decode rawKey, decode rawValue ) of
                ( Just k, Just v ) ->
                    acc |> Result.map (Dict.update k (\old -> Just (Maybe.withDefault [] old ++ [ v ])))

                _ ->
                    Err ("Expected a percent-encoded query parameter, received " ++ quoted seg ++ ". Write a literal % as %25.")
    in
    url.query
        |> Maybe.withDefault ""
        |> String.split "&"
        |> List.filter (not << String.isEmpty)
        |> List.foldl add (Ok Dict.empty)


remixOne : String -> Dict String (List String) -> Result String (Maybe String)
remixOne key params =
    case Dict.get key params of
        Nothing ->
            Ok Nothing

        Just [ v ] ->
            Ok (Just v)

        Just _ ->
            Err ("Expected " ++ key ++ " once, received it twice or more. Keep one " ++ key ++ "=... parameter.")


parseRemix : Url -> Result String Remix
parseRemix url =
    remixParams url
        |> Result.andThen
            (\params ->
                Result.map3 (\a b c -> ( a, b, c )) (remixOne "src" params) (remixOne "t" params) (remixOne "filter" params)
                    |> Result.andThen
                        (\( srcRaw, tRaw, filterRaw ) ->
                            parseRemixSrc srcRaw
                                |> Result.andThen
                                    (\src ->
                                        parseRemixRange tRaw
                                            |> Result.andThen
                                                (\( start, end ) ->
                                                    Result.map2 (\filter notes -> { src = src, start = start, end = end, filter = filter, notes = notes })
                                                        (parseRemixFilter filterRaw)
                                                        (parseRemixNotes start end (Dict.get "note" params |> Maybe.withDefault []))
                                                )
                                    )
                        )
            )


youtubeHosts : List String
youtubeHosts =
    [ "youtube.com", "www.youtube.com", "m.youtube.com", "www.youtube-nocookie.com" ]


parseRemixSrc : Maybe String -> Result String Source
parseRemixSrc maybeSrc =
    let
        raw =
            Maybe.withDefault "" maybeSrc
    in
    if String.any (\c -> c == '\\' || Char.toCode c < 32 || Char.toCode c == 127) raw then
        Err ("Expected src without a backslash or control character, received " ++ quoted raw ++ ". A browser reads a backslash as a slash and loads another host.")

    else
        case Url.fromString raw of
            Just u ->
                let
                    host =
                        String.toLower u.host

                    id =
                        String.dropLeft (String.length "/embed/") u.path

                    path =
                        String.toLower u.path
                in
                if List.member host youtubeHosts then
                    -- A browser resolves ".." and "%2e%2e" before it requests the page, so only the plain id alphabet may follow /embed/.
                    if String.startsWith "/embed/" u.path && id /= "" && String.all (\c -> (Char.isAlphaNum c && Char.toCode c < 128) || c == '_' || c == '-') id then
                        Ok
                            (YoutubeEmbed
                                { protocol = Url.Https
                                , host = host
                                , port_ = Nothing
                                , path = "/embed/" ++ id
                                , query = u.query
                                , fragment = Nothing
                                }
                            )

                    else
                        Err ("Expected a YouTube src of the form https://www.youtube.com/embed/<id>, received " ++ quoted (Url.toString u) ++ ". A watch page refuses to load in an embed.")

                else if String.endsWith ".mp3" path || String.endsWith ".m4a" path then
                    Ok (Audio u)

                else
                    Ok (Video u)

            Nothing ->
                Err ("Expected src to be an http or https URL, received " ++ quoted raw ++ ". Add src=<episode src>.")


parseRemixRange : Maybe String -> Result String ( Float, Float )
parseRemixRange maybeT =
    let
        fail =
            Err ("Expected t=<start>,<end> with 0 <= start < end in plain decimal seconds, received " ++ quoted (Maybe.withDefault "no t parameter" maybeT) ++ ". Example: t=90,150.")
    in
    case maybeT |> Maybe.map (String.split ",") of
        Just [ a, b ] ->
            case ( finite a, finite b ) of
                ( Just start, Just end ) ->
                    if 0 <= start && start < end then
                        Ok ( start, end )

                    else
                        fail

                _ ->
                    fail

        _ ->
            fail


parseRemixFilter : Maybe String -> Result String (Maybe Filter)
parseRemixFilter maybeName =
    case maybeName of
        Nothing ->
            Ok Nothing

        Just name ->
            case List.filter (\f -> filterName f == name) allFilters of
                f :: _ ->
                    Ok (Just f)

                [] ->
                    Err ("Expected filter to be one of " ++ String.join ", " (List.map filterName allFilters) ++ ", received " ++ quoted name ++ ".")


parseRemixNotes : Float -> Float -> List String -> Result String (List Note)
parseRemixNotes start end raws =
    let
        one raw =
            let
                fail =
                    Err ("Expected note=<seconds>:<text> with " ++ String.fromFloat start ++ " <= seconds < " ++ String.fromFloat end ++ " and some text, received " ++ quoted raw ++ ".")
            in
            case String.indexes ":" raw of
                i :: _ ->
                    case finite (String.left i raw) of
                        Just at ->
                            let
                                text =
                                    String.dropLeft (i + 1) raw
                            in
                            if start <= at && at < end && not (String.isEmpty (String.trim text)) then
                                Ok { at = at, text = text }

                            else
                                fail

                        Nothing ->
                            fail

                [] ->
                    fail
    in
    List.foldr (\raw acc -> Result.map2 (::) (one raw) acc) (Ok []) raws


finite : String -> Maybe Float
finite s =
    String.toFloat s
        |> Maybe.andThen
            (\x ->
                if isNaN x || isInfinite x || String.contains "e" (String.fromFloat x) then
                    Nothing

                else
                    Just x
            )


quoted : String -> String
quoted s =
    "\"" ++ s ++ "\""


activeNotes : Float -> List Note -> List Note
activeNotes now =
    List.filter (\n -> n.at <= now && now < n.at + noteSeconds)



-- REVIEW: <audio> and <video> clip with a media fragment (`src#t=start,end`): the browser seeks and stops, with no JS. Alternative: seek and pause from timeupdate. It needs a decoder per element and races with autoplay.


mediaClipSrc : Url -> Float -> Float -> Url
mediaClipSrc src start end =
    { src | fragment = Just ("t=" ++ String.fromFloat start ++ "," ++ String.fromFloat end) }



-- REVIEW: A YouTube embed clips with the start and end query parameters, which take whole seconds: the clip widens to the enclosing seconds.


youtubeClipSrc : Url -> Float -> Float -> Url
youtubeClipSrc src start end =
    let
        kept =
            src.query
                |> Maybe.withDefault ""
                |> String.split "&"
                |> List.filter (\p -> not (String.isEmpty p || String.startsWith "start=" p || String.startsWith "end=" p))

        extra =
            "start=" ++ String.fromInt (floor start) ++ "&end=" ++ String.fromInt (ceiling end)
    in
    { src | query = Just (String.join "&" (kept ++ [ extra ])) }



-- REVIEW: "clip" is a link to /remix, not a copy button. The remix page shows its own link in a read-only input to copy. Alternative: a clipboard port. It adds a port and JS for what select-and-copy does. The range starts at the current second and runs 60 s; YouTube iframes report no time, so their clip starts at 0.


clipHref : Url -> Float -> String
clipHref src position =
    let
        start =
            floor position
    in
    "/remix?src=" ++ Url.percentEncode (Url.toString src) ++ "&t=" ++ String.fromInt start ++ "," ++ String.fromInt (start + 60)


onTimeUpdate : Html.Attribute Msg
onTimeUpdate =
    Html.Events.on "timeupdate" (D.at [ "target", "currentTime" ] D.float |> D.map TimeUpdated)


clock : Float -> String
clock seconds =
    let
        s =
            floor seconds
    in
    String.fromInt (s // 60) ++ ":" ++ String.padLeft 2 '0' (String.fromInt (modBy 60 s))



-- REVIEW: Annotations overlay only on <video>, where timeupdate gives the time. Audio and YouTube iframes list every note under the player. Alternative: the YouTube IFrame API. It needs a script and a port.


viewRemix : Float -> { link : String, result : Result String Remix } -> Html Msg
viewRemix position { link, result } =
    case result of
        Err err ->
            div [ class "rows", id "remix-error" ] [ p [] [ text err ], a [ href "/" ] [ text "Back to telecasts" ] ]

        Ok r ->
            let
                filterClass =
                    r.filter |> Maybe.map (\f -> [ class ("filter-" ++ filterName f) ]) |> Maybe.withDefault []

                noteList =
                    ul [ class "remix-note-list" ]
                        (List.map (\n -> li [] [ text (clock n.at ++ " " ++ n.text) ]) r.notes)
            in
            div [ class "rows", id "player-section" ]
                [ case r.src of
                    YoutubeEmbed u ->
                        div []
                            [ iframe (filterClass ++ [ id "player", src (Url.toString (youtubeClipSrc u r.start r.end)), A.autoplay True, A.attribute "sandbox" "allow-scripts allow-same-origin allow-presentation allow-popups", A.attribute "allow" "fullscreen; autoplay; encrypted-media; picture-in-picture", A.attribute "allowfullscreen" "true" ]) []
                            , noteList
                            ]

                    Audio u ->
                        div []
                            [ audio (filterClass ++ [ id "player", src (Url.toString (mediaClipSrc u r.start r.end)), A.controls True, A.autoplay True ]) []
                            , noteList
                            ]

                    Video u ->
                        div [ class "remix-stage" ]
                            [ video (filterClass ++ [ id "player", src (Url.toString (mediaClipSrc u r.start r.end)), A.controls True, A.autoplay True, onTimeUpdate ]) []
                            , div [ class "remix-overlay" ] (List.map (\n -> p [] [ text n.text ]) (activeNotes position r.notes))
                            ]
                , div [ id "player-info" ]
                    [ h2 [] [ text (clock r.start ++ " to " ++ clock r.end) ]
                    , input [ class "remix-link", A.readonly True, value link, A.attribute "aria-label" "Link to this remix" ] []
                    ]
                ]
