-- | The TV picture as small RGB thumbnails: (adb screenrecord ->) ffmpeg.
module Ambilight.Capture (Source (..), Reader (..), newReader, runReader, stopReader, ffmpegArgs) where

import Control.Concurrent (threadDelay)
import Control.Exception (SomeException, finally, try)
import Control.Monad (unless)
import System.Posix.Signals (signalProcess, sigKILL)
import qualified Data.ByteString as B
import Data.IORef
import System.IO (Handle, IOMode (..), hClose, openFile)
import System.Process
import Ambilight.Colour (thumbRows)
import Ambilight.Log (say)

data Source
  = Tv String String -- ^ ADB serial, capture size
  | TestPicture      -- ^ generated moving picture: checks decoding and colours without a TV

data Reader = Reader
  { pixels :: Int
  , latest :: IORef (Maybe B.ByteString)
  , frames :: IORef Int
  , stopped :: IORef Bool
  , running :: IORef [ProcessHandle]
  }

newReader :: Int -> IO Reader
newReader n = Reader n <$> newIORef Nothing <*> newIORef 0 <*> newIORef False <*> newIORef []

-- | ffmpeg arguments: input, scaled to one column per LED, raw RGB out.
ffmpegArgs :: Source -> Int -> [String]
ffmpegArgs source n =
  ["-hide_banner", "-loglevel", "error"]
    <> input
    <> [ "-vf", "scale=" <> show n <> ":" <> show thumbRows <> ":flags=area", "-fps_mode", "passthrough"
       , "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1" ]
  where
    input = case source of
      TestPicture -> ["-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15"]
      -- (-probesize 32 / -analyzeduration 0 make ffmpeg fail to detect this stream)
      Tv _ _ -> ["-threads", "1", "-flags", "low_delay", "-f", "h264", "-i", "pipe:0"]

devNull :: IOMode -> IO Handle
devNull = openFile "/dev/null"

-- | Keeps the latest thumbnail until 'stopReader'.
runReader :: Source -> Reader -> IO ()
runReader source r = loop
  where
    size = pixels r * thumbRows * 3
    loop = do
      stop <- readIORef (stopped r)
      unless stop $ do
        errH <- devNull WriteMode
        input <- case source of
          TestPicture -> UseHandle <$> devNull ReadMode
          Tv serial capSize -> do
            inH <- devNull ReadMode
            (_, Just out, _, ph) <-
              createProcess (proc "adb" [ "-s", serial, "exec-out", "screenrecord", "--output-format=h264"
                                        , "--size=" <> capSize, "--bit-rate=1000000", "--time-limit=180", "-" ])
                { std_in = UseHandle inH, std_out = CreatePipe, std_err = UseHandle errH }
            writeIORef (running r) [ph]
            pure (UseHandle out)
        (_, Just out, _, ff) <-
          createProcess (proc "ffmpeg" (ffmpegArgs source (pixels r))) {std_in = input, std_out = CreatePipe}
        modifyIORef' (running r) (ff :)
        say ("Capturing: " <> case source of TestPicture -> "test picture"; Tv serial _ -> "TV " <> serial)
        let readFrames = do
              chunk <- try (B.hGet out size)
              case chunk of
                Right d | B.length d == size -> do
                  writeIORef (latest r) (Just d)
                  modifyIORef' (frames r) (+ 1)
                  readFrames
                Right _ -> pure ()
                Left (_ :: SomeException) -> pure ()
        readFrames `finally` (killAll >> hClose out)
        stop' <- readIORef (stopped r)
        unless stop' $ do
          -- screenrecord ends after 180 s (an Android limit): just start it again.
          say "Picture stream ended, restarting in 1 s."
          threadDelay 1000000
          loop
    killAll = do
      procs <- readIORef (running r)
      mapM_ (\p -> kill p >> waitForProcess p) procs
      writeIORef (running r) []

-- | Ends the capture; the reading thread then gets end of file.
stopReader :: Reader -> IO ()
stopReader r = do
  writeIORef (stopped r) True
  procs <- readIORef (running r)
  mapM_ kill procs

kill :: ProcessHandle -> IO ()
kill p = getPid p >>= mapM_ (signalProcess sigKILL)
