-- | Timestamped log lines on standard output (log.txt when started by ambilight).
module Ambilight.Log (say) where

import Data.Time (defaultTimeLocale, formatTime, getZonedTime)
import System.IO (hFlush, hPutStr, stdout)

say :: String -> IO ()
say msg = do
  now <- getZonedTime
  hPutStr stdout (formatTime defaultTimeLocale "%H:%M:%S " now <> msg <> "\n")
  hFlush stdout

