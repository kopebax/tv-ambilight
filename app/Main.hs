module Main (main) where

import Ambilight.A3
import Ambilight.Capture
import Ambilight.Colour
import Ambilight.Log (say)
import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Concurrent.STM
import Control.Exception (SomeException, finally, onException, try)
import Control.Monad (forM, forM_, unless, void, when)
import Data.IORef
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe, isNothing)
import GHC.Clock (getMonotonicTime)
import Options.Applicative
import System.Directory (findExecutable)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..), exitWith, exitFailure)
import System.IO (BufferMode (..), hPutStrLn, hSetBuffering, stderr, stdout)
import System.Posix.Signals (Handler (..), installHandler, sigINT, sigTERM)
import System.Process (readProcessWithExitCode, rawSystem)
import System.Timeout (timeout)
import Text.Printf (printf)

data Options = Options
  { optTv :: Maybe String
  , optLed :: Maybe String
  , optPixels :: Maybe Int
  , optMode :: Mode
  , optSaturation :: Double
  , optGamma :: Double
  , optBrightness :: Double
  , optSmoothing :: Double
  , optSize :: String
  , optTest :: Bool
  , optNoLed :: Bool
  , optPause :: Maybe String
  }

-- | How often a frame may be sent (skipped while the controller is busy).
sendHz :: Double
sendHz = 60

options :: Parser Options
options =
  Options
    <$> optional (strOption (long "tv" <> metavar "HOST[:PORT]"
          <> help "ADB address of the TV, port 5555 by default (environment: TV)"))
    <*> optional (strOption (long "led" <> metavar "HOST" <> help "address of the A3 controller (environment: LED)"))
    <*> optional (option auto (long "pixels" <> metavar "N"
          <> help "number of LEDs set in the controller (default 70, environment: PIXELS)"))
    <*> option mode (long "mode" <> value Columns <> metavar "columns|single"
          <> help "columns = the picture from left to right along the strip; single = one colour")
    <*> option auto (long "saturation" <> value 1.3 <> showDefault <> help "saturation boost (1 = unchanged)")
    <*> option auto (long "gamma" <> value 1.2 <> showDefault <> help "above 1 darkens dark scenes more")
    <*> option auto (long "brightness" <> value 1.0 <> showDefault <> help "brightness multiplier, 0-1")
    <*> option auto (long "smoothing" <> value 0.25 <> showDefault <> help "smoothing time constant [s]")
    <*> strOption (long "size" <> value "320x180" <> showDefault <> help "capture resolution")
    <*> switch (long "test" <> help "use a generated picture instead of the TV")
    <*> switch (long "no-led" <> help "do not drive the strip, only measure")
    <*> optional (strOption (long "pause-service" <> metavar "NAME"
          <> help "systemd service that also drives the strip, stopped while this runs (environment: PAUSE_SERVICE)"))
  where
    mode = eitherReader $ \case
      "columns" -> Right Columns
      "single" -> Right Single
      m -> Left ("unknown mode " <> m <> ": columns or single")

env :: String -> IO (Maybe String)
env name = (\case Just v | not (null v) -> Just v; _ -> Nothing) <$> lookupEnv name

failWith :: String -> IO a
failWith msg = hPutStrLn stderr ("tv-ambilight: " <> msg) >> exitWith (ExitFailure 2)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  o <- execParser (info (options <**> helper) (fullDesc <> progDesc "EXPERIMENT: LED strip in the colours of the TV screen"))
  tv <- maybe (env "TV") (pure . Just) (optTv o)
  led <- maybe (env "LED") (pure . Just) (optLed o)
  pause <- maybe (env "PAUSE_SERVICE") (pure . Just) (optPause o)
  pixels <- case optPixels o of
    Just n -> pure n
    Nothing -> env "PIXELS" >>= \case
      Nothing -> pure 70
      Just v -> case reads v of [(n, "")] -> pure n; _ -> failWith ("PIXELS is not a number: " <> v)
  when (not (optTest o) && isNothing tv) $ failWith "no TV address: use --tv, set TV or try --test"
  when (not (optNoLed o) && isNothing led) $ failWith "no LED controller address: use --led, set LED or try --no-led"
  when (pixels < 1) $ failWith "--pixels must be positive"
  let serial = fmap (\a -> if ":" `isInfixOf` a then a else a <> ":5555") tv -- adb -s needs the full serial
  forM_ ("ffmpeg" : ["adb" | not (optTest o)]) $ \tool ->
    findExecutable tool >>= \case
      Nothing -> hPutStrLn stderr (tool <> " not found.") >> exitFailure
      Just _ -> pure ()
  source <- case (optTest o, serial) of
    (False, Just s) -> do
      (_, out, err) <- fromMaybe (ExitFailure 1, "", "timeout") <$> timeout 15000000 (readProcessWithExitCode "adb" ["connect", s] "")
      say ("adb: " <> trim (if null out then err else out))
      (_, st, _) <- readProcessWithExitCode "adb" ["-s", s, "get-state"] ""
      unless (trim st == "device") $ do
        hPutStrLn stderr ("The TV is not ready (state: " <> (if null (trim st) then "none" else trim st)
          <> "). Enable network debugging and accept the 'Allow debugging?' prompt on the TV.")
        exitFailure
      pure (Tv s (optSize o))
    _ -> pure TestPicture
  service <- case pause of
    Just name | not (optNoLed o) -> do
      active <- rawSystem "systemctl" ["is-active", "--quiet", name]
      pure (if active == ExitSuccess then Just name else Nothing) -- not running: nothing to stop or bring back
    _ -> pure Nothing
  forM_ service $ \name -> do
    void (rawSystem "sudo" ["-n", "systemctl", "stop", name])
    say ("Service " <> name <> " stopped for now.")
  run o pixels source (if optNoLed o then Nothing else led) `finally` forM_ service (\name -> do
    void (rawSystem "sudo" ["-n", "systemctl", "start", name])
    say ("Service " <> name <> " started again."))
  where
    trim = unwords . words

run :: Options -> Int -> Source -> Maybe String -> IO ()
run o pixels source led = do
  stop <- newTVarIO False
  forM_ [sigINT, sigTERM] $ \sig -> installHandler sig (Catch (atomically (writeTVar stop True))) Nothing
  reader <- newReader pixels
  done <- newEmptyMVar
  _ <- forkFinally (runReader source reader) (\_ -> putMVar done ())
  let stopCapture = do
        stopReader reader -- kills adb/ffmpeg -> the reading thread gets end of file
        void (timeout 3000000 (takeMVar done))
  strip <- mapM connectLed led `onException` stopCapture
  let body = do
        count <- forM strip $ \(s, _) -> do
          n <- fromMaybe pixels . points <$> status s
          when (n < pixels) $ ioError (userError ("the controller has " <> show n <> " LEDs set, fewer than --pixels " <> show pixels))
          pure n
        start <- getMonotonicTime
        shown <- newIORef (replicate pixels (0, 0, 0))
        sent <- newIORef (0 :: Int)
        lastReport <- newIORef start
        lastTick <- newIORef start
        let loop = do
              now <- getMonotonicTime
              dt <- (now -) <$> readIORef lastTick
              writeIORef lastTick now
              readIORef (latest reader) >>= mapM_ (\frame -> do
                let target = targetColours (optMode o) (optSaturation o) (optGamma o) frame
                    -- smoothing over time (time constant in seconds)
                    a = 1 - exp (-dt / max 0.01 (optSmoothing o))
                modifyIORef' shown (zipWith (\(tr, tg, tb) (sr, sg, sb) -> (sr + (tr - sr) * a, sg + (tg - sg) * a, sb + (tb - sb) * a)) target)
                colours <- map (\(r, g, b) -> (byte r, byte g, byte b)) <$> readIORef shown
                case strip of
                  Nothing -> modifyIORef' sent (+ 1)
                  Just (s, _) -> do
                    waiting <- unsentBytes s
                    when (waiting <= 3 * pixels + 30) $ do
                      r <- try (setZones s (fromMaybe pixels count) colours)
                      case r of
                        Right () -> modifyIORef' sent (+ 1)
                        Left (e :: SomeException) -> say ("LED controller: " <> show e))
              since <- readIORef lastReport
              when (now - since >= 5) $ do
                pictures <- readIORef (frames reader)
                n <- readIORef sent
                (r, g, b) <- (!! (pixels `div` 2)) <$> readIORef shown
                say (printf "picture %4.1f fps, strip %4.1f fps, middle of the strip RGB (%d, %d, %d)"
                       (fromIntegral pictures / (now - since)) (fromIntegral n / (now - since))
                       (round r :: Int) (round g :: Int) (round b :: Int))
                writeIORef (frames reader) 0
                writeIORef sent 0
                writeIORef lastReport now
              stopping <- readTVarIO stop
              unless stopping $ threadDelay (round (1e6 / sendHz)) >> loop
        loop
  body `finally` (say "Stopping..." >> stopCapture >> mapM_ restore strip)
  where
    byte c = fromIntegral (max 0 (min 255 (round (c * optBrightness o) :: Int)))
    connectLed host = do
      s <- connectStrip host
      wasOn <- (/= Just False) . isOn <$> status s
      unless wasOn $ do
        say "The strip was off: turning it on, it will be turned off again at exit."
        setPower s True
      pure (s, wasOn)
    restore (s, wasOn) = do
      unless wasOn $ do
        r <- try (setPower s False) -- as it was before
        case r of
          Right () -> say "Strip turned off, as it was before."
          Left (e :: SomeException) -> say ("LED controller: " <> show e)
      closeStrip s
