{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE FlexibleContexts #-}

module Main where

import Control.Concurrent
import Control.DeepSeq (force)
import Control.Exception (SomeException, evaluate, throwIO, try)
import Control.Monad (forM_, forM, when)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as B8
import Data.Char (isDigit, isSpace, toLower)
import Data.List (intercalate, isInfixOf, isPrefixOf)
import Data.List.NonEmpty (fromList)
import Database.Redis
import qualified Options.Applicative as OA
import System.Environment (getArgs, getExecutablePath)
import System.Exit (ExitCode(..), exitFailure)
import System.IO (hPutStrLn, stderr)
import System.Process (readProcessWithExitCode)
import Data.Time.Clock
import Text.Read (readMaybe)


data Scenario = ScenarioA | ScenarioB | ScenarioC deriving (Eq, Show)

data OutputFormat = FormatCsv | FormatHuman deriving (Eq, Show)

data Config = Config
  { cfgScenario :: Scenario
  , cfgThreads :: Int
  , cfgOps :: Int
  , cfgPayloadBytes :: Int
  , cfgBatchSize :: Int
  , cfgWarmupSeconds :: Int
  , cfgHost :: String
  , cfgPort :: Int
  , cfgFormat :: OutputFormat
  , cfgInternalWorker :: Bool
  }

data CoreResult = CoreResult
  { crScenario :: String
  , crThreads :: Int
  , crOps :: Int
  , crPayloadBytes :: Int
  , crBatchSize :: Int
  , crSeconds :: Double
  , crOpsPerSec :: Double
  , crNotes :: String
  }

corePrefix :: String
corePrefix = "CORE,"

data RtsStats = RtsStats
  { rsAllocatedBytes :: Integer
  , rsMaxResidency :: Integer
  , rsGcTimeSec :: Double
  , rsGcCpuPct :: Double
  , rsProductivityPct :: Double
  }

formatName :: OutputFormat -> String
formatName FormatCsv = "csv"
formatName FormatHuman = "human"

scenarioReadM :: OA.ReadM Scenario
scenarioReadM = OA.eitherReader $ \s ->
  case map toLower s of
    "a" -> Right ScenarioA
    "b" -> Right ScenarioB
    "c" -> Right ScenarioC
    _ -> Left "scenario must be one of: A, B, C"

formatReadM :: OA.ReadM OutputFormat
formatReadM = OA.eitherReader $ \s ->
  case map toLower s of
    "csv" -> Right FormatCsv
    "human" -> Right FormatHuman
    _ -> Left "format must be one of: csv, human"

positiveReadM :: String -> OA.ReadM Int
positiveReadM label = OA.eitherReader $ \s ->
  case readMaybe s of
    Just n | n > 0 -> Right n
    _ -> Left (label ++ " must be a positive integer")

configParser :: OA.Parser Config
configParser =
  Config
    <$> OA.option scenarioReadM
      ( OA.long "scenario"
        <> OA.metavar "A|B|C"
        <> OA.help "Benchmark scenario"
      )
    <*> OA.option (positiveReadM "--threads")
      ( OA.long "threads"
        <> OA.metavar "N"
        <> OA.value 8
        <> OA.showDefault
        <> OA.help "Number of worker threads"
      )
    <*> OA.option (positiveReadM "--ops")
      ( OA.long "ops"
        <> OA.metavar "N"
        <> OA.value 200000
        <> OA.showDefault
        <> OA.help "Total measured operations"
      )
    <*> OA.option (positiveReadM "--payload-bytes")
      ( OA.long "payload-bytes"
        <> OA.metavar "N"
        <> OA.value 65536
        <> OA.showDefault
        <> OA.help "Payload size for scenario B/C setup"
      )
    <*> OA.option (positiveReadM "--batch-size")
      ( OA.long "batch-size"
        <> OA.metavar "N"
        <> OA.value 1000
        <> OA.showDefault
        <> OA.help "Pipeline batch size for scenario C"
      )
    <*> OA.option (positiveReadM "--warmup-seconds")
      ( OA.long "warmup-seconds"
        <> OA.metavar "N"
        <> OA.value 2
        <> OA.showDefault
        <> OA.help "Warmup duration in seconds"
      )
    <*> OA.strOption
      ( OA.long "host"
        <> OA.metavar "HOST"
        <> OA.value "127.0.0.1"
        <> OA.showDefault
        <> OA.help "Redis host"
      )
    <*> OA.option (positiveReadM "--port")
      ( OA.long "port"
        <> OA.metavar "PORT"
        <> OA.value 6379
        <> OA.showDefault
        <> OA.help "Redis TCP port"
      )
    <*> OA.option formatReadM
      ( OA.long "format"
        <> OA.metavar "csv|human"
        <> OA.value FormatCsv
        <> OA.showDefaultWith formatName
        <> OA.help "Final output format"
      )
    <*> OA.switch
      ( OA.long "internal-worker"
        <> OA.internal
        <> OA.help "Internal use only"
      )

parserInfo :: OA.ParserInfo Config
parserInfo =
  OA.info
    (OA.helper <*> configParser)
    ( OA.fullDesc
      <> OA.progDesc "Protocol benchmark with wrapper RTS parsing"
      <> OA.header "hedis-bench-protocol"
    )

parseArgs :: [String] -> IO Config
parseArgs args = OA.handleParseResult (OA.execParserPure OA.defaultPrefs parserInfo args)

mkConnInfo :: Config -> ConnectInfo
mkConnInfo cfg =
  defaultConnectInfo
    { connectAddr = ConnectAddrHostPort (cfgHost cfg) (fromIntegral (cfgPort cfg))
    , connectMaxConnections = max 64 (cfgThreads cfg + 4)
    }

flushAndSetupA :: Connection -> IO ()
flushAndSetupA conn = runRedis conn $ do
  _ <- flushdb
  let kvPairs = [ (B8.pack ("k:" ++ show i), "v") | i <- [1 .. 10000 :: Int] ]
  _ <- mset (fromList kvPairs)
  pure ()

flushAndSetupB :: Config -> Connection -> IO ()
flushAndSetupB cfg conn = runRedis conn $ do
  _ <- flushdb
  let payload = BS.replicate (cfgPayloadBytes cfg) 120
      kvPairs = [ (B8.pack ("kb:" ++ show i), payload) | i <- [1 .. 1000 :: Int] ]
  _ <- mset (fromList kvPairs)
  pure ()

flushAndSetupC :: Config -> Connection -> IO ()
flushAndSetupC cfg conn = runRedis conn $ do
  _ <- flushdb
  let target = 4 * 1024 * 1024
      minPayload = max 1024 (target `div` cfgBatchSize cfg)
      payloadSize = max (cfgPayloadBytes cfg) minPayload
      payload = BS.replicate payloadSize 65
      kvPairs = [ (B8.pack ("kc:" ++ show i), payload) | i <- [1 .. cfgBatchSize cfg] ]
  _ <- mset (fromList kvPairs)
  pure ()

splitOps :: Int -> Int -> [Int]
splitOps total nThreads =
  let (q, r) = total `divMod` nThreads
   in [if i < r then q + 1 else q | i <- [0 .. nThreads - 1]]

runWorkers :: [IO Int] -> IO Int
runWorkers workerActs = do
  results <- newMVar ([] :: [Either SomeException Int])
  sigs <- forM workerActs $ \act -> do
    startSig <- newEmptyMVar
    doneSig <- newEmptyMVar
    _ <- forkIO $ do
            _ <- takeMVar startSig
            result <- try act
            modifyMVar_ results (pure . (result :))
            putMVar doneSig ()
    pure (startSig, doneSig)

  forM_ sigs $ \(startSig, _) -> putMVar startSig ()
  forM_ sigs $ \(_, doneSig) -> takeMVar doneSig
  rs <- readMVar results
  case [e | Left e <- rs] of
    (e:_) -> throwIO e
    [] -> pure $! sum [v | Right v <- rs]

warmup :: Config -> IO Int -> IO ()
warmup cfg action = do
  start <- getCurrentTime
  let loop = do
        _ <- action
        now <- getCurrentTime
        when ((realToFrac (diffUTCTime now start) :: Double) < fromIntegral (cfgWarmupSeconds cfg)) loop
  loop

mkCoreResult :: String -> Config -> Int -> Double -> String -> CoreResult
mkCoreResult scenario cfg doneOps secs notes =
  CoreResult
    { crScenario = scenario
    , crThreads = cfgThreads cfg
    , crOps = doneOps
    , crPayloadBytes = cfgPayloadBytes cfg
    , crBatchSize = cfgBatchSize cfg
    , crSeconds = secs
    , crOpsPerSec = fromIntegral doneOps / secs
    , crNotes = notes
    }

runScenarioA :: Config -> Connection -> IO CoreResult
runScenarioA cfg conn = do
  flushAndSetupA conn
  let nThreads = cfgThreads cfg
      chunks = splitOps (cfgOps cfg) nThreads
      worker :: Int -> IO Int
      worker tOps = do
        let go 0 !acc = return acc
            go i !acc = do
                  let keyIx = (i `mod` 10000) + 1
                  runRedis conn (get (B8.pack ("k:" ++ show keyIx))) >>= \reply ->
                    case reply of
                      Right (Just v) | v == "v" -> do
                        _ <- liftIO $ evaluate (force v)
                        go (i - 1) (acc + 1)
                      _ -> error "Scenario A: unexpected GET reply"
        go tOps 0

      warmAction = runWorkers (map worker chunks)
  warmup cfg warmAction
  start <- getCurrentTime
  doneOps <- runWorkers (map worker chunks)
  stop <- getCurrentTime
  pure $ mkCoreResult "A" cfg doneOps (realToFrac (diffUTCTime stop start)) "small_get"

runScenarioB :: Config -> Connection -> IO CoreResult
runScenarioB cfg conn = do
  flushAndSetupB cfg conn
  let nThreads = cfgThreads cfg
      chunks = splitOps (cfgOps cfg) nThreads
      worker :: Int -> IO (Int)
      worker tOps = do
        let go 0 acc = return acc
            go i !acc = do
                let keyIx = (i `mod` 1000) + 1
                runRedis conn (get (B8.pack ("kb:" ++ show keyIx))) >>= \reply ->
                  case reply of
                    Right (Just v) | BS.length v == cfgPayloadBytes cfg -> do
                      _ <- liftIO $ evaluate (force v)
                      go (i - 1) (acc + 1)
                    _ -> error "Scenario B: unexpected GET reply"
        go tOps 0

      warmAction = runWorkers (map worker chunks)
  warmup cfg warmAction
  start <- getCurrentTime
  doneOps <- runWorkers (map worker chunks)
  stop <- getCurrentTime
  pure $ mkCoreResult "B" cfg doneOps (realToFrac (diffUTCTime stop start)) "large_get"

runScenarioC :: Config -> Connection -> IO CoreResult
runScenarioC cfg conn = do
  flushAndSetupC cfg conn
  let nThreads = cfgThreads cfg
      chunks = splitOps (cfgOps cfg) nThreads
      requestKeys = [B8.pack ("kc:" ++ show i) | i <- [1 .. cfgBatchSize cfg]]
      worker tOps = runRedis conn $ do
        let oneBatch = do
              vals <- mapM get requestKeys
              case sequence vals of
                Left _ -> error "Scenario C: command error"
                Right xs -> do
                  when (length xs /= cfgBatchSize cfg) $ error "Scenario C: batch size mismatch"
                  let payloadLens = [BS.length v | Just v <- xs]
                  when (length payloadLens /= cfgBatchSize cfg) $ error "Scenario C: missing values"
                  _ <- liftIO $ evaluate (force payloadLens)
                  pure ()
            go i !acc
              | i >= tOps = pure acc
              | otherwise = oneBatch >> go (i + 1) (acc + cfgBatchSize cfg)
        go (0 :: Int) 0

      warmAction = runWorkers (map worker chunks)
  warmup cfg warmAction
  start <- getCurrentTime
  doneOps <- runWorkers (map worker chunks)
  stop <- getCurrentTime
  pure $ mkCoreResult "C" cfg doneOps (realToFrac (diffUTCTime stop start)) "pipelined_batch"

runScenario :: Config -> Connection -> IO CoreResult
runScenario cfg conn =
  case cfgScenario cfg of
    ScenarioA -> runScenarioA cfg conn
    ScenarioB -> runScenarioB cfg conn
    ScenarioC -> runScenarioC cfg conn

renderCoreCsv :: CoreResult -> String
renderCoreCsv r =
  intercalate ","
    [ crScenario r
    , show (crThreads r)
    , show (crOps r)
    , show (crPayloadBytes r)
    , show (crBatchSize r)
    , show (crSeconds r)
    , show (crOpsPerSec r)
    , crNotes r
    ]

parseCoreCsv :: String -> Either String CoreResult
parseCoreCsv s =
  case splitBy ',' s of
    [scenario, threadsS, opsS, payloadS, batchS, secsS, opsPerSecS, notes] ->
      case ( readMaybe threadsS :: Maybe Int
           , readMaybe opsS :: Maybe Int
           , readMaybe payloadS :: Maybe Int
           , readMaybe batchS :: Maybe Int
           , readMaybe secsS :: Maybe Double
           , readMaybe opsPerSecS :: Maybe Double
           ) of
        (Just threadsV, Just opsV, Just payloadV, Just batchV, Just secsV, Just opsPerSecV) ->
          Right
            CoreResult
              { crScenario = scenario
              , crThreads = threadsV
              , crOps = opsV
              , crPayloadBytes = payloadV
              , crBatchSize = batchV
              , crSeconds = secsV
              , crOpsPerSec = opsPerSecV
              , crNotes = notes
              }
        _ -> Left "Failed to parse CORE csv fields"
    _ -> Left "CORE csv field count mismatch"

trim :: String -> String
trim = dropWhileEnd isSpace . dropWhile isSpace
  where
    dropWhileEnd p = reverse . dropWhile p . reverse

splitBy :: Char -> String -> [String]
splitBy sep = go []
  where
    go acc [] = [reverse acc]
    go acc (c:cs)
      | c == sep = reverse acc : go [] cs
      | otherwise = go (c : acc) cs

parseDoubleToken :: String -> Maybe Double
parseDoubleToken tok = readMaybe (filter isNumChar tok)
  where
    isNumChar c = isDigit c || c == '.' || c == '-'

parseIntegerToken :: String -> Maybe Integer
parseIntegerToken tok = readMaybe (filter isDigit tok)

parseRtsStats :: String -> Either String RtsStats
parseRtsStats stderrText =
  let ls = lines stderrText
      alloc = firstMatch parseAllocated ls
      resid = firstMatch parseResidency ls
      gcT = firstMatch parseGcTime ls
      mutT = firstMatch parseMutTime ls
      gcPctExplicit = firstMatch parseGcPct ls
      gcPctComputed = do
        gcv <- gcT
        mutv <- mutT
        let denom = gcv + mutv
        if denom > 0 then Just (100 * gcv / denom) else Nothing
      gcPct = case gcPctExplicit of
        Just v -> Just v
        Nothing -> gcPctComputed
      prod = firstMatch parseProductivity ls
   in case (alloc, resid, gcT, gcPct, prod) of
        (Just a, Just r, Just gct, Just gcp, Just p) ->
          Right
            RtsStats
              { rsAllocatedBytes = a
              , rsMaxResidency = r
              , rsGcTimeSec = gct
              , rsGcCpuPct = gcp
              , rsProductivityPct = p
              }
        _ -> Left "Failed to parse RTS stats from worker stderr"

firstMatch :: (a -> Maybe b) -> [a] -> Maybe b
firstMatch _ [] = Nothing
firstMatch f (x:xs) =
  case f x of
    Just v -> Just v
    Nothing -> firstMatch f xs

parseAllocated :: String -> Maybe Integer
parseAllocated l
  | "bytes allocated in the heap" `isInfixOf` l =
      case words (trim l) of
        (w:_) -> parseIntegerToken w
        _ -> Nothing
  | otherwise = Nothing

parseResidency :: String -> Maybe Integer
parseResidency l
  | "bytes maximum residency" `isInfixOf` l =
      case words (trim l) of
        (w:_) -> parseIntegerToken w
        _ -> Nothing
  | otherwise = Nothing

parseGcTime :: String -> Maybe Double
parseGcTime l =
  case words (trim l) of
    "GC":"time":w:_ -> parseDoubleToken w
    _ -> Nothing

parseGcPct :: String -> Maybe Double
parseGcPct l =
  case words (trim l) of
    "%GC":"time":w:_ -> parseDoubleToken w
    _ -> Nothing

parseMutTime :: String -> Maybe Double
parseMutTime l =
  case words (trim l) of
    "MUT":"time":w:_ -> parseDoubleToken w
    _ -> Nothing

parseProductivity :: String -> Maybe Double
parseProductivity l =
  case words (trim l) of
    "Productivity":w:_ -> parseDoubleToken w
    _ -> Nothing

findCoreLine :: String -> Either String String
findCoreLine out =
  case filter (isPrefixOf corePrefix) (lines out) of
    [] -> Left "Missing CORE line in worker stdout"
    xs -> Right (last xs)

renderFinalCsv :: CoreResult -> RtsStats -> String
renderFinalCsv core rts =
  intercalate ","
    [ crScenario core
    , show (crThreads core)
    , show (crOps core)
    , show (crPayloadBytes core)
    , show (crBatchSize core)
    , show (crSeconds core)
    , show (crOpsPerSec core)
    , show (rsAllocatedBytes rts)
    , show (rsMaxResidency rts)
    , show (rsGcTimeSec rts)
    , show (rsGcCpuPct rts)
    , show (rsProductivityPct rts)
    , crNotes core
    ]

renderFinalHuman :: CoreResult -> RtsStats -> String
renderFinalHuman core rts =
  unlines
    [ "Scenario: " ++ crScenario core
    , "Threads: " ++ show (crThreads core)
    , "Ops: " ++ show (crOps core)
    , "Payload bytes: " ++ show (crPayloadBytes core)
    , "Batch size: " ++ show (crBatchSize core)
    , "Seconds: " ++ show (crSeconds core)
    , "Ops/sec: " ++ show (crOpsPerSec core)
    , "Allocated bytes: " ++ show (rsAllocatedBytes rts)
    , "Max residency: " ++ show (rsMaxResidency rts)
    , "GC time (sec): " ++ show (rsGcTimeSec rts)
    , "GC CPU (%): " ++ show (rsGcCpuPct rts)
    , "Productivity (%): " ++ show (rsProductivityPct rts)
    , "Notes: " ++ crNotes core
    ]

runWorker :: Config -> IO ()
runWorker cfg = do
  conn <- connect (mkConnInfo cfg)
  core <- runScenario cfg conn
  putStrLn (corePrefix ++ renderCoreCsv core)

runWrapper :: [String] -> Config -> IO ()
runWrapper rawArgs cfg = do
  exe <- getExecutablePath
  let workerArgs = filter (/= "--internal-worker") rawArgs ++ ["--internal-worker"]
      rtsArgs = ["+RTS", "-s", "-N", "-RTS"]
  (code, out, err) <- readProcessWithExitCode exe (workerArgs ++ rtsArgs) ""
  case code of
    ExitFailure c -> do
      hPutStrLn stderr $ "Worker failed with exit code: " ++ show c
      hPutStrLn stderr "--- worker stdout ---"
      hPutStrLn stderr out
      hPutStrLn stderr "--- worker stderr ---"
      hPutStrLn stderr err
      exitFailure
    ExitSuccess -> do
      core <-
        case findCoreLine out of
          Left e -> do
            hPutStrLn stderr e
            hPutStrLn stderr "--- worker stdout ---"
            hPutStrLn stderr out
            exitFailure
          Right line ->
            case parseCoreCsv (drop (length corePrefix) line) of
              Left e -> do
                hPutStrLn stderr e
                hPutStrLn stderr $ "CORE line: " ++ line
                exitFailure
              Right c -> pure c
      rts <-
        case parseRtsStats err of
          Left e -> do
            hPutStrLn stderr e
            hPutStrLn stderr "--- worker stderr ---"
            hPutStrLn stderr err
            exitFailure
          Right r -> pure r
      case cfgFormat cfg of
        FormatCsv -> putStrLn (renderFinalCsv core rts)
        FormatHuman -> putStrLn (renderFinalHuman core rts)

main :: IO ()
main = do
  args <- getArgs
  cfg <- parseArgs args
  if cfgInternalWorker cfg
    then runWorker cfg
    else runWrapper args cfg
