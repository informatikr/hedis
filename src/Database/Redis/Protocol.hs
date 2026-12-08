{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

module Database.Redis.Protocol (Reply(..), reply, renderRequest) where

import Control.DeepSeq
import Data.ByteString.Char8 (ByteString)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as LB
import Data.RESP (RespExpr(..), RespMessage(..), parseMessage)
import GHC.Generics
import Scanner (Scanner)

-- |Low-level representation of replies from the Redis server.
data Reply = SingleLine ByteString
           | Error ByteString
           | Integer Integer
           | Bulk (Maybe ByteString)
           | MultiBulk (Maybe [Reply])
         deriving (Eq, Show, Generic)

instance NFData Reply

------------------------------------------------------------------------------
-- Request
--
renderRequest :: [ByteString] -> ByteString
renderRequest req = B.concat (argCnt:args)
  where
    argCnt = B.concat ["*", showBS (length req), crlf]
    args   = map renderArg req

renderArg :: ByteString -> ByteString
renderArg arg = B.concat ["$",  argLen arg, crlf, arg, crlf]
  where
    argLen = showBS . B.length

showBS :: (Show a) => a -> ByteString
showBS = B.pack . show

crlf :: ByteString
crlf = "\r\n"

------------------------------------------------------------------------------
-- Reply parser
--
{-# INLINE reply #-}
reply :: Scanner Reply
reply = respMessageToReply <$> parseMessage

respMessageToReply :: RespMessage -> Reply
respMessageToReply (RespReply expr) = respExprToReply expr
respMessageToReply (RespPush pushType payload)
  -- Keep pub/sub push messages wire-compatible with existing pub/sub decoder,
  -- i.e. ["message", chan, payload], ["subscribe", chan, count], etc.
  | pushType == "pubsub" = MultiBulk (Just (map respExprToReply payload))
  -- Preserve non-pubsub push frames in a generic array-like shape.
  | otherwise = MultiBulk (Just (SingleLine pushType : map respExprToReply payload))

respExprToReply :: RespExpr -> Reply
respExprToReply expr =
  case expr of
    RespString s -> SingleLine s
    RespBlob s -> Bulk (Just s)
    RespStreamingBlob s -> Bulk (Just (LB.toStrict s))
    RespStringError e -> Error e
    RespBlobError e -> Error e
    RespArray rs -> MultiBulk (Just (map respExprToReply rs))
    RespInteger n -> Integer (fromIntegral n)
    RespNull -> Bulk Nothing
    RespBool True -> Integer 1
    RespBool False -> Integer 0
    RespDouble d -> Bulk (Just (doubleToRedisString d))
    RespVerbatimString s -> Bulk (Just s)
    RespVerbatimMarkdown s -> Bulk (Just s)
    RespBigInteger i -> Bulk (Just (showBS i))
    RespMap kvs -> MultiBulk (Just (concatMap flatten kvs))
      where
        flatten (k, v) = [respExprToReply k, respExprToReply v]
    RespSet rs -> MultiBulk (Just (map respExprToReply rs))
    RespAttribute _ inner -> respExprToReply inner


doubleToRedisString :: Double -> ByteString
doubleToRedisString d
  | isInfinite d && d > 0 = "+inf"
  | isInfinite d && d < 0 = "-inf"
  | isNaN d = "nan"
  | otherwise = showBS d
