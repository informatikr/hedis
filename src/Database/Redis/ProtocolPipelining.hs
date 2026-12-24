{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards #-}

-- |A module for automatic, optimal protocol pipelining.
--
--  Protocol pipelining is a technique in which multiple requests are written
--  out to a single socket without waiting for the corresponding responses.
--  The pipelining of requests results in a dramatic improvement in protocol
--  performance.
--
--  [Optimal Pipelining] uses the least number of network packets possible
--
--  [Automatic Pipelining] means that requests are implicitly pipelined as much
--      as possible, i.e. as long as a request's response is not used before any
--      subsequent requests.
--
module Database.Redis.ProtocolPipelining (
  Connection,
  connect, connectWithHooks, beginReceiving, disconnect, request, send, sendPubSub, recv, flush, fromCtx, fromCtxWithHooks, withCtx, withCtxWithHooks, hooks
) where

import           Prelude
import           Control.Concurrent (ThreadId, forkIO, killThread)
import           Control.Concurrent.Async (withAsync)
import           Control.Concurrent.MVar (MVar, modifyMVar_, newMVar, swapMVar)
import           Control.Concurrent.STM
import           Control.Exception (SomeException, bracketOnError, catch, throwIO, toException, try)
import           Control.Monad
import qualified Scanner
import qualified Data.ByteString as S
import qualified Network.TLS as TLS
import           System.IO.Unsafe (unsafeInterleaveIO)

import           Database.Redis.Protocol
import qualified Database.Redis.ConnectionContext as CC
import           Database.Redis.Hooks

type ReplySlot = TMVar (Either SomeException Reply)

data ReplyItem
  = Await ReplySlot
  | Ready Reply
  | Failed SomeException

data Connection = Conn
  { connCtx          :: CC.ConnectionContext
  , connReplies      :: TQueue ReplyItem
  , connPending      :: TQueue ReplySlot
  , connPendingCnt   :: TVar Int
  , connReaderThread :: MVar (Maybe ThreadId)
  , connClosed       :: TVar Bool
  , hooks            :: Hooks
  }

mkConn :: CC.ConnectionContext -> Hooks -> IO Connection
mkConn connCtx hooks = do
  connReplies <- newTQueueIO
  connPending <- newTQueueIO
  connPendingCnt <- newTVarIO 0
  connReaderThread <- newMVar Nothing
  connClosed <- newTVarIO False
  pure Conn{..}

fromCtx :: CC.ConnectionContext -> IO Connection
fromCtx ctx = mkConn ctx defaultHooks

fromCtxWithHooks :: CC.ConnectionContext -> Hooks -> IO Connection
fromCtxWithHooks ctx h = mkConn ctx h

-- |Borrow a context, stopping its reader before returning without closing it.
-- Lazy replies must be evaluated inside the action.
withCtx :: CC.ConnectionContext -> (Connection -> IO a) -> IO a
withCtx ctx = withCtxWithHooks ctx defaultHooks

withCtxWithHooks :: CC.ConnectionContext -> Hooks -> (Connection -> IO a) -> IO a
withCtxWithHooks ctx h action = do
  conn <- fromCtxWithHooks ctx h
  withAsync (readerMain conn) $ \_ -> action conn

connect :: CC.ConnectAddr -> Maybe Int -> Maybe TLS.ClientParams -> IO Connection
connect connectAddr timeoutOpt mTlsParams = connectWithHooks connectAddr timeoutOpt mTlsParams defaultHooks

connectWithHooks :: CC.ConnectAddr -> Maybe Int -> Maybe TLS.ClientParams -> Hooks -> IO Connection
connectWithHooks connectAddr timeoutOpt mTlsParams h =
  bracketOnError
    (CC.connect connectAddr timeoutOpt mTlsParams)
    CC.disconnect
    (`mkConn` h)

beginReceiving :: Connection -> IO ()
beginReceiving conn =
  modifyMVar_ (connReaderThread conn) $ \case
    Just tid -> pure (Just tid)
    Nothing -> do
      tid <- forkIO (readerMain conn)
      pure (Just tid)

-- |Close connection and stop reader loop.
disconnect :: Connection -> IO ()
disconnect conn@Conn{..} = do
  let disconnEx = toException CC.ConnectionLost
  atomically $ writeTVar connClosed True
  failPendingSlots conn disconnEx
  atomically $ writeTQueue connReplies (Failed disconnEx)
  mTid <- swapMVar connReaderThread Nothing
  -- Important: stop reader first, then close context. Otherwise reader may keep
  -- the handle MVar locked while disconnect waits, causing deadlocks.
  maybe (pure ()) killThread mTid
  CC.disconnect connCtx

send :: Connection -> S.ByteString -> IO ()
send = sendInternal NormalMsg

sendPubSub :: Connection -> S.ByteString -> IO ()
sendPubSub = sendInternal PubSubMsg

data MsgType = NormalMsg | PubSubMsg

-- |Write the request to the socket output buffer, without actually sending.
--  The 'Handle' is 'hFlush'ed when reading replies from the 'connCtx'.
sendInternal :: MsgType -> Connection -> S.ByteString -> IO ()
sendInternal msgType conn@Conn{..} requestData = do
  atomically $ do
    closed <- readTVar connClosed
    when closed $ throwSTM CC.ConnectionLost
    case msgType of
        NormalMsg -> do
            slot <- newEmptyTMVar
            pending <- readTVar connPendingCnt
            writeTQueue connReplies (Await slot)
            writeTQueue connPending slot
            let !p = pending + 1
            writeTVar connPendingCnt p
        PubSubMsg ->  return ()

  sent <- try (sendHook hooks (CC.send connCtx) requestData)
  case sent of
    Right () -> return ()
    Left ex -> do
      failConnection conn ex
      throwIO (ex :: SomeException)

-- |Take a reply-thunk from future replies.
--
-- This function keeps lazy waiting semantics for request-bound replies by
-- returning a thunk that blocks only when evaluated.
recv :: Connection -> IO Reply
recv Conn{..} =
  receiveHook hooks $ do
    item <- atomically $ readTQueue connReplies
    case item of
      Ready r -> pure r
      Failed ex -> do
        atomically $ writeTQueue connReplies (Failed ex)
        throwIO ex
      Await slot -> unsafeInterleaveIO $ do
        result <- atomically (tryTakeTMVar slot) >>= \case
          Just ready -> pure ready
          Nothing -> do
            CC.ioErrorToConnLost (CC.flush connCtx)
            atomically (takeTMVar slot)
        atomically $ modifyTVar' connPendingCnt (\n -> max 0 (n - 1))
        case result of
          Left ex -> throwIO ex
          Right r -> pure r

-- | Flush the socket. Normally, the socket is flushed by the reader loop,
-- but for the multithreaded pub/sub code, the sending thread needs to
-- explicitly flush subscription change requests.
flush :: Connection -> IO ()
flush Conn{..} = CC.flush connCtx

-- |Send a request and receive the corresponding reply.
request :: Connection -> S.ByteString -> IO Reply
request conn req = send conn req >> recv conn

readerMain :: Connection -> IO ()
readerMain conn@Conn{..} = loop S.empty `catch` failConnection conn
  where
    loop rest = do
        (r, rest') <- readNextReply conn rest
        atomically $ dispatchReply r
        loop rest'
    dispatchReply r = do
        closed <- readTVar connClosed
        unless (closed) $ do
            tryReadTQueue connPending >>= \case
                -- This is code is only OK in a RESP2, when the connection
                -- is either in pubsub or normal mode. For RESP3 dispatch should
                -- happen based on the message structure
                Nothing -> writeTQueue connReplies (Ready r)
                Just slot -> do
                    putTMVar slot (Right r)
                    modifyTVar' connPendingCnt (subtract 1)

failConnection :: Connection -> SomeException -> IO ()
failConnection Conn{..} ex = atomically $ do
    closed <- readTVar connClosed
    unless closed $ do
        writeTVar connClosed True
        writeTQueue connReplies (Failed ex)
        slots <- flushTQueue connPending
        forM_ slots $ \slot -> do
          tryPutTMVar slot (Left ex)

failPendingSlots :: Connection -> SomeException -> IO ()
failPendingSlots Conn{..} ex = do
  let go = atomically (tryReadTQueue connPending) >>= \case
        Nothing -> pure ()
        Just slot -> do
          atomically $ do
            _ <- tryPutTMVar slot (Left ex)
            pure ()
          go
  go

readNextReply :: Connection -> S.ByteString -> IO (Reply, S.ByteString)
readNextReply conn rest = do
  scanResult <- Scanner.scanWith (readMore conn) reply rest
  case scanResult of
    Scanner.Fail{} -> CC.errConnClosed
    Scanner.More{} -> error "Hedis: parseWith returned Partial"
    Scanner.Done rest' r -> pure (r, rest')

readMore :: Connection -> IO S.ByteString
readMore conn@Conn{..} = CC.ioErrorToConnLost $ do
  flush conn
  CC.recv connCtx
