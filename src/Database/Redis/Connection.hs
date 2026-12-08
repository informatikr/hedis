{-# LANGUAGE TupleSections #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE OverloadedStrings #-}
module Database.Redis.Connection where

import Control.Exception
import qualified Control.Monad.Catch as Catch
import Control.Monad.IO.Class(liftIO, MonadIO)
import Control.Monad(when, forM_)
import Control.Concurrent.MVar(MVar, newMVar)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as Char8
import Data.Functor(void)
import qualified Data.IntMap.Strict as IntMap
import Data.Pool
import qualified Data.Time as Time
import Network.TLS (ClientParams)
import qualified Data.HashMap.Strict as HM
import qualified Data.Text as T

import qualified Database.Redis.ProtocolPipelining as PP
import Database.Redis.Core(Redis, Hooks, runRedisInternal, runRedisClusteredInternal, defaultHooks)
import Database.Redis.Protocol(Reply(..))
import Database.Redis.Cluster(ShardMap(..), Node, Shard(..))
import qualified Database.Redis.Cluster as Cluster
import qualified Database.Redis.ConnectionContext as CC
import Database.Redis.Commands
    ( ping
    , hello
    , select
    , authOpts
    , defaultAuthOpts
    , AuthOpts(..)
    , clusterInfo
    , clusterSlots
    , command
    , ClusterInfoResponseState (..)
    , ClusterInfoResponse (..)
    , ClusterSlotsResponse(..)
    , ClusterSlotsResponseEntry(..)
    , ClusterSlotsNode(..))

--------------------------------------------------------------------------------
-- Connection
--

-- |A threadsafe pool of network connections to a Redis server. Use the
--  'connect' function to create one.
data Connection
    = NonClusteredConnection (Pool PP.Connection)
    | ClusteredConnection (MVar ShardMap) (Pool Cluster.Connection)

-- | Negotiated wire protocol.
--
-- Redis defaults to RESP2. Set to 'RESP3' to issue a HELLO negotiation
-- command during connection initialization.
data ProtocolMode = RESP2 | RESP3
  deriving (Eq, Show)

-- |Information for connnecting to a Redis server.
--
-- It is recommended to not use the 'ConnInfo' data constructor directly.
-- Instead use 'defaultConnectInfo' and update it with record syntax. For
-- example to connect to a password protected Redis server running on localhost
-- and listening to the default port:
--
-- @
-- myConnectInfo :: ConnectInfo
-- myConnectInfo = defaultConnectInfo {connectAuth = Just \"secret\"}
-- @
--
-- Or better yet, use 'parseConnectInfo' to parse a URL.
--
data ConnectInfo = ConnInfo
    { connectAddr           :: !CC.ConnectAddr
    , connectAuth           :: !(Maybe B.ByteString)
    -- ^ When the server is protected by a password, set 'connectAuth' to 'Just'
    --   the password. Each connection will then authenticate by the 'auth'
    --   command.
    , connectUsername       :: !(Maybe B.ByteString)
    -- ^ When ACL is used set 'connectUsername' as the user.
    , connectDatabase       :: !Integer
    -- ^ Each connection will 'select' the database with the given index.
    , connectMaxConnections :: !Int
    -- ^ Maximum number of connections to keep open. The smallest acceptable
    --   value is 1.
    , connectNumStripes     :: !(Maybe Int)
    -- ^ Number of stripes in the connection pool.
    , connectMaxIdleTime    :: !Time.NominalDiffTime
    -- ^ Amount of time for which an unused connection is kept open. The
    --   smallest acceptable value is 0.5 seconds. If the @timeout@ value in
    --   your redis.conf file is non-zero, it should be larger than
    --   'connectMaxIdleTime'.
    , connectTimeout        :: !(Maybe Time.NominalDiffTime)
    -- ^ Optional timeout until connection to Redis gets
    --   established. 'ConnectTimeoutException' gets thrown if no socket
    --   get connected in this interval of time.
    , connectTLSParams      :: !(Maybe ClientParams)
    -- ^ Optional TLS parameters. TLS will be enabled if this is provided.
    , connectHooks          :: !Hooks
    -- ^ Connection hooks. See "Database.Redis.Hooks" for usage and examples.
    , connectPoolLabel      :: !T.Text
    -- ^ Label of the connection pool for instrumentation.
    , connectProtocolMode   :: !ProtocolMode
    -- ^ Protocol used on connection setup. 'RESP2' keeps legacy behavior,
    --   while 'RESP3' performs HELLO negotiation.
    } deriving Show

data ConnectError = ConnectAuthError Reply
                  | ConnectHelloError Reply
                  | ConnectSelectError Reply
    deriving (Eq, Show)

instance Exception ConnectError

-- |Default information for connecting:
--
-- @
--  connectAddr           = ConnectAddrHostPort \"localhost\" 6379 -- Redis default port
--  connectAuth           = Nothing         -- No password
--  connectUsername       = Nothing         -- No user
--  connectDatabase       = 0               -- SELECT database 0
--  connectMaxConnections = 50              -- Up to 50 connections
--  connectNumStripes     = Just 1          -- A single stripe
--  connectMaxIdleTime    = 30              -- Keep open for 30 seconds
--  connectTimeout        = Nothing         -- Don't add timeout logic
--  connectTLSParams      = Nothing         -- Do not use TLS
--  connectHooks          = defaultHooks    -- Do nothing
--  connectPoolLabel      = ""              -- no label
--  connectProtocolMode   = RESP2           -- legacy protocol mode
-- @
--
defaultConnectInfo :: ConnectInfo
defaultConnectInfo = ConnInfo
    { connectAddr           = CC.ConnectAddrHostPort "localhost" 6379
    , connectAuth           = Nothing
    , connectUsername       = Nothing
    , connectDatabase       = 0
    , connectMaxConnections = 50
    , connectNumStripes     = Just 1
    , connectMaxIdleTime    = 30
    , connectTimeout        = Nothing
    , connectTLSParams      = Nothing
    , connectHooks          = defaultHooks
    , connectPoolLabel      = ""
    , connectProtocolMode   = RESP2
    }

createConnection :: ConnectInfo -> IO PP.Connection
createConnection ConnInfo{..} = do
    let timeoutOptUs =
          round . (1000000 *) <$> connectTimeout
    -- In a case of an asynchronous exception happening after
    -- connection is created but not yet initialized opened connection
    -- could be lost, in order to fix that we use 'bracketOnError'
    bracketOnError
      (PP.connectWithHooks connectAddr timeoutOptUs connectTLSParams connectHooks)
      PP.disconnect
      $ \conn' -> do
        PP.beginReceiving conn'
        runRedisInternal conn' $ do
          -- AUTH
          forM_ connectAuth $ \pass -> do
            resp <- authOpts pass defaultAuthOpts{ authOptsUsername = connectUsername}
            case resp of
              Left r -> liftIO $ throwIO $ ConnectAuthError r
              _      -> return ()

          -- HELLO RESP3 negotiation
          when (connectProtocolMode == RESP3) $ do
            resp <- hello
            case resp of
              Left r -> liftIO $ throwIO $ ConnectHelloError r
              Right r@(Error _) -> liftIO $ throwIO $ ConnectHelloError r
              Right _ -> return ()

          -- SELECT
          when (connectDatabase /= 0) $ do
            resp <- select connectDatabase
            case resp of
              Left r -> liftIO $ throwIO $ ConnectSelectError r
              _      -> return ()
        return conn'

-- | Constructs a 'Connection' pool to a Redis server designated by the
--  given 'ConnectInfo'.
--
-- The function always succeeds, because the first connection is not actually established
-- until the first call to the server.
connect :: ConnectInfo -> IO Connection
connect cInfo@ConnInfo{..} = NonClusteredConnection <$>
    newPool (setPoolLabel connectPoolLabel . setNumStripes connectNumStripes $ defaultPoolConfig (createConnection cInfo) PP.disconnect (realToFrac connectMaxIdleTime) connectMaxConnections)

-- |Constructs a 'Connection' pool to a Redis server designated by the
--  given 'ConnectInfo', then tests if the server is actually there.
--
--  Throws an 'ConnectError' exception if the connection to the Redis server can't be
--  established.
checkedConnect :: ConnectInfo -> IO Connection
checkedConnect connInfo = do
    bracketOnError
        (connect connInfo)
        (disconnect)
        $ \conn -> do
            runRedis conn $ void ping
            return conn

-- |Constructs a 'Connection' pool to a Redis cluster designated by the
--  given 'ConnectInfo', then tests if the server is actually there.
--
--  Throws an 'ClusterConnectError' exception if the connection to the Redis server can't be
--  established.
checkedConnectCluster :: ConnectInfo -> IO Connection
checkedConnectCluster connInfo = do
    bracketOnError
        (connectCluster connInfo)
        (disconnect)
        $ \conn -> do
           res <- runRedis conn clusterInfo
           case res of
             Right r -> case clusterInfoResponseState r of
               OK -> pure conn
               Down -> throwIO $ ClusterDownError r
             Left e -> throwIO $ ClusterConnectError e

newtype ClusterDownError = ClusterDownError ClusterInfoResponse
  deriving (Eq, Show)

instance Exception ClusterDownError

-- |Destroy all idle resources in the pool, works for all types of the connection.
disconnect :: Connection -> IO ()
disconnect (NonClusteredConnection pool) = destroyAllResources pool
disconnect (ClusteredConnection _ pool) = destroyAllResources pool

-- | Memory bracket around 'connect' and 'disconnect'.
withConnect :: (Catch.MonadMask m, MonadIO m) => ConnectInfo -> (Connection -> m c) -> m c
withConnect connInfo = Catch.bracket (liftIO $ connect connInfo) (liftIO . disconnect)

-- | Memory bracket around 'checkedConnect' and 'disconnect'
withCheckedConnect :: ConnectInfo -> (Connection -> IO c) -> IO c
withCheckedConnect connInfo = bracket (checkedConnect connInfo) disconnect

-- |Interact with a Redis datastore specified by the given 'Connection'.
--
--  Each call of 'runRedis' takes a network connection from the 'Connection'
--  pool and runs the given 'Redis' action. Calls to 'runRedis' may thus block
--  while all connections from the pool are in use.
runRedis :: Connection -> Redis a -> IO a
runRedis (NonClusteredConnection pool) redis =
    withResource pool $ \conn -> runRedisInternal conn redis
runRedis (ClusteredConnection _ pool) redis =
    withResource pool $ \conn -> runRedisClusteredInternal conn (refreshShardMap conn) redis

-- |Interact with a Redis datastore specified by the given 'Connection', but return early
--  if acquiring from the connection pool would block.
--
--  Like 'runRedis', but if all connections in the 'Connection' pool are used, it
--  immediately returns 'Nothing'. This can be useful for logging purposes.
runRedisNonBlocking :: Connection -> Redis a -> IO (Maybe a)
runRedisNonBlocking (NonClusteredConnection pool) redis =
  tryWithResource pool $ \conn -> runRedisInternal conn redis
runRedisNonBlocking (ClusteredConnection _ pool) redis =
    tryWithResource pool $ \conn -> runRedisClusteredInternal conn (refreshShardMap conn) redis

newtype ClusterConnectError = ClusterConnectError Reply
    deriving (Eq, Show)

instance Exception ClusterConnectError

-- |Constructs a 'ShardMap' of connections to clustered nodes. The argument is
-- a 'ConnectInfo' for any node in the cluster
--
-- Some Redis commands are currently not supported in cluster mode
-- - CONFIG, AUTH
-- - SCAN
-- - MOVE, SELECT
-- - RESET
connectCluster :: ConnectInfo -> IO Connection
connectCluster bootstrapConnInfo = do
    bracket (createConnection bootstrapConnInfo) PP.disconnect $ \conn -> do
        slotsResponse <- runRedisInternal conn clusterSlots
        shardMapVar <- case slotsResponse of
            Left e -> throwIO $ ClusterConnectError e
            Right slots -> do
                shardMap <- shardMapFromClusterSlotsResponse slots
                newMVar shardMap
        commandInfos <- runRedisInternal conn command
        let timeoutOptUs =
              round . (1000000 *) <$> connectTimeout bootstrapConnInfo
        case commandInfos of
            Left e -> throwIO $ ClusterConnectError e
            Right infos -> do
                pool <- newPool (setPoolLabel (connectPoolLabel bootstrapConnInfo)
                                $ setNumStripes (connectNumStripes bootstrapConnInfo)
                                $ defaultPoolConfig
                                    (Cluster.connectWith
                                      (connectUsername bootstrapConnInfo)
                                      (connectAuth bootstrapConnInfo)
                                      (connectTLSParams bootstrapConnInfo)
                                      infos shardMapVar timeoutOptUs
                                      $ connectHooks bootstrapConnInfo)
                                    Cluster.disconnect
                                    (realToFrac $ connectMaxIdleTime bootstrapConnInfo)
                                    (connectMaxConnections bootstrapConnInfo))
                return $ ClusteredConnection shardMapVar pool

shardMapFromClusterSlotsResponse :: ClusterSlotsResponse -> IO ShardMap
shardMapFromClusterSlotsResponse ClusterSlotsResponse{..} = ShardMap <$> foldr mkShardMap (pure IntMap.empty)  clusterSlotsResponseEntries where
    mkShardMap :: ClusterSlotsResponseEntry -> IO (IntMap.IntMap Shard) -> IO (IntMap.IntMap Shard)
    mkShardMap ClusterSlotsResponseEntry{..} accumulator = do
        accumulated <- accumulator
        let master = nodeFromClusterSlotNode True clusterSlotsResponseEntryMaster
        let replicas = map (nodeFromClusterSlotNode False) clusterSlotsResponseEntryReplicas
        let shard = Shard master replicas
        let slotMap = IntMap.fromList $ map (, shard) [clusterSlotsResponseEntryStartSlot..clusterSlotsResponseEntryEndSlot]
        return $ IntMap.union slotMap accumulated
    nodeFromClusterSlotNode :: Bool -> ClusterSlotsNode -> Node
    nodeFromClusterSlotNode isMaster ClusterSlotsNode{..} =
        let hostname = Char8.unpack clusterSlotsNodeIP
            role = if isMaster then Cluster.Master else Cluster.Slave
        in
            Cluster.Node clusterSlotsNodeID role hostname (toEnum clusterSlotsNodePort)

refreshShardMap :: Cluster.Connection -> IO ShardMap
refreshShardMap Cluster.Connection{connectionNodes=nodeConns} = do
    let Cluster.NodeConnection{nodeConnectionContext=ctx} = head $ HM.elems nodeConns
    pipelineConn <- PP.fromCtx ctx
    _ <- PP.beginReceiving pipelineConn
    slotsResponse <- runRedisInternal pipelineConn clusterSlots
    case slotsResponse of
        Left e -> throwIO $ ClusterConnectError e
        Right slots -> shardMapFromClusterSlotsResponse slots
