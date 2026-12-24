{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE LambdaCase #-}
module Main (main) where

import qualified Test.Framework as Test
import Database.Redis
import Tests
import PubSubTest (testPubSubThreaded)
import System.Environment (lookupEnv)
import Text.Read (readMaybe)
import Network.Socket (PortNumber)

main :: IO ()
main = do
    redisPort <- ((readMaybe @PortNumber =<<) <$> lookupEnv "REDIS_PORT") >>= \case
            Just port -> return port
            _ -> return 6379
    host <- lookupEnv "REDIS_HOST" >>= \case
        Just host -> return host
        Nothing -> return "localhost"

    let ci = defaultConnectInfo
              { connectAddr = ConnectAddrHostPort host redisPort
              , connectProtocolMode = RESP3
              }

    conn <- connect ci
    Test.defaultMain (tests conn)


tests :: Connection -> [Test.Test]
tests conn = map ($ conn) $ concat
    [ [ testConstantSpacePipelining
      , testPipelining
      , testForceErrorReply
      , testTransaction
      , testPubSub
      , testEcho
      , testPing
      , testSelect
      ]
    , testPubSubThreaded
      -- should always be run last as connection gets closed after it
    , [testQuit]
    ]
