{-# LANGUAGE CApiFFI, OverloadedStrings #-}

-- | A Magic Home A3 addressable LED controller over the local network.
--
-- Messages are those of the flux_led library: a checksummed inner message
-- inside a numbered, checksummed wrapper. The controller listens on TCP 5577.
module Ambilight.A3
  ( Strip
  , Status (..)
  , connectStrip
  , status
  , setPower
  , setZones
  , unsentBytes
  , closeStrip
    -- * Messages
  , checksummed
  , wrapped
  , stateQuery
  , stripSettingQuery
  , powerMessage
  , zoneMessage
  , parseMessages
  ) where

import Control.Concurrent (forkIO, killThread, ThreadId)
import Control.Concurrent.STM
import Control.Exception (SomeException, bracketOnError, try, throwIO)
import Control.Monad (void)
import qualified Data.ByteString as B
import Data.Bits (shiftL, shiftR, (.&.))
import Data.IORef
import Data.Word (Word8)
import Foreign.C.Types (CInt (..), CULong (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek)
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import System.Timeout (timeout)

-- * Messages

-- | The message followed by the low byte of its sum.
checksummed :: [Word8] -> B.ByteString
checksummed msg = B.pack (msg <> [fromIntegral (sum (map fromIntegral msg :: [Int]))])

-- | An inner message (with its checksum) in the outer wrapper, with a counter.
wrapped :: Word8 -> B.ByteString -> B.ByteString
wrapped counter inner =
  checksummed ([0xB0, 0xB1, 0xB2, 0xB3, 0x00, 0x01, 0x01, counter, hi n, lo n] <> B.unpack inner)
  where
    n = B.length inner

hi, lo :: Int -> Word8
hi n = fromIntegral (n `shiftR` 8)
lo n = fromIntegral (n .&. 0xFF)

-- | Asks for the state; the controller answers 0x81 with the power at byte 2.
stateQuery :: B.ByteString
stateQuery = checksummed [0x81, 0x8A, 0x8B]

-- | Asks for the strip settings, among them the number of LEDs.
stripSettingQuery :: B.ByteString
stripSettingQuery = checksummed [0x63, 0x12, 0x21, 0x0F]

powerMessage :: Bool -> B.ByteString
powerMessage on = checksummed [0x71, if on then 0x23 else 0x24, 0x0F]

-- | Static colours for a strip of the given length; the colours are spread
-- evenly over it and the last one fills the rest.
zoneMessage :: Int -> [(Word8, Word8, Word8)] -> B.ByteString
zoneMessage points colours =
  checksummed ([0x59, hi bits, lo bits] <> concatMap (\(r, g, b) -> [r, g, b]) leds <> [0x00, 0x1E, 0x01, 100, 0x00])
  where
    bits = 9 + points * 3
    zone = points `div` length colours
    spread = concatMap (replicate zone) colours
    leds = spread <> replicate (points - length spread) (last colours)

-- | Complete messages at the start of the received bytes (inner messages taken
-- out of their wrappers), and the bytes left over.
parseMessages :: B.ByteString -> ([B.ByteString], B.ByteString)
parseMessages buf
  | B.null buf = ([], buf)
  | B.head buf == 0xB0 =
      if B.length buf < 10
        then ([], buf)
        else
          let n = (fromIntegral (B.index buf 8) `shiftL` 8) + fromIntegral (B.index buf 9)
              total = 10 + n + 1
           in if B.length buf < total
                then ([], buf)
                else more (B.take n (B.drop 10 buf)) (B.drop total buf)
  | B.head buf == 0x81 =
      if B.length buf < 14 then ([], buf) else more (B.take 14 buf) (B.drop 14 buf)
  | otherwise = more (B.take 1 buf) (B.drop 1 buf) -- unknown: skip it byte by byte
  where
    more m rest = let (ms, left) = parseMessages rest in (m : ms, left)

-- * Connection

data Status = Status {isOn :: Maybe Bool, points :: Maybe Int}

data Strip = Strip
  { host :: String
  , conn :: IORef (Maybe (Socket, ThreadId))
  , counter :: IORef Word8
  , state :: TVar Status
  }

foreign import capi unsafe "sys/ioctl.h ioctl" c_ioctl :: CInt -> CULong -> Ptr CInt -> IO CInt

-- | Bytes the controller has not yet taken (sent, not acknowledged).
unsentBytes :: Strip -> IO Int
unsentBytes s =
  readIORef (conn s) >>= \case
    Nothing -> pure 0
    Just (sock, _) -> withFdSocket sock $ \fd -> alloca $ \p -> do
      rc <- c_ioctl fd 0x5411 p -- SIOCOUTQ
      if rc == 0 then fromIntegral <$> peek p else pure 0

open' :: Strip -> IO (Socket, ThreadId)
open' s = do
  let hints = defaultHints {addrSocketType = Stream}
  addr : _ <- getAddrInfo (Just hints) (Just (host s)) (Just "5577")
  sock <- bracketOnError (openSocket addr) close $ \sock -> do
    setSocketOption sock NoDelay 1
    r <- timeout 5000000 (connect sock (addrAddress addr))
    maybe (throwIO (userError ("no answer from " <> host s))) pure r
    pure sock
  reader <- forkIO (receive sock B.empty)
  let c = (sock, reader)
  writeIORef (conn s) (Just c)
  pure c
  where
    receive sock buf = do
      chunk <- try @SomeException (recv sock 4096)
      case chunk of
        Right d | not (B.null d) -> do
          let (msgs, rest) = parseMessages (buf <> d)
          mapM_ note msgs
          receive sock rest
        _ -> pure ()
    note m
      | B.length m == 14, B.head m == 0x81 =
          atomically (modifyTVar' (state s) (\st -> st {isOn = Just (B.index m 2 == 0x23)}))
      | B.length m == 11, B.index m 1 == 0x63 =
          let n = (fromIntegral (B.index m 2) `shiftL` 8) + fromIntegral (B.index m 3)
           in atomically (modifyTVar' (state s) (\st -> st {points = Just n}))
      | otherwise = pure ()

send' :: Strip -> B.ByteString -> IO ()
send' s msg = do
  (sock, _) <- readIORef (conn s) >>= maybe (open' s) pure
  r <- try (sendAll sock msg)
  case r of
    Right () -> pure ()
    Left (e :: SomeException) -> closeStrip s >> throwIO e

sendWrapped :: Strip -> B.ByteString -> IO ()
sendWrapped s inner = do
  c <- atomicModifyIORef' (counter s) (\n -> (if n == 254 then 0 else n + 1, n))
  send' s (wrapped c inner)

-- | Connects and reads the power state and the number of LEDs.
connectStrip :: String -> IO Strip
connectStrip h = do
  s <- Strip h <$> newIORef Nothing <*> newIORef 0 <*> newTVarIO (Status Nothing Nothing)
  send' s stateQuery
  answered <- waitFor s (\st -> isOn st /= Nothing)
  if not answered
    then closeStrip s >> throwIO (userError ("the LED controller at " <> h <> " does not answer"))
    else do
      sendWrapped s stripSettingQuery
      void (waitFor s (\st -> points st /= Nothing))
      pure s

waitFor :: Strip -> (Status -> Bool) -> IO Bool
waitFor s ok = do
  timer <- registerDelay 5000000
  atomically $
    (readTVar (state s) >>= check . ok >> pure True)
      `orElse` (readTVar timer >>= check >> pure False)

status :: Strip -> IO Status
status = readTVarIO . state

setPower :: Strip -> Bool -> IO ()
setPower s on = do
  sendWrapped s (powerMessage on)
  atomically (modifyTVar' (state s) (\st -> st {isOn = Just on}))

-- | Static colours, one per LED (or spread over the strip).
setZones :: Strip -> Int -> [(Word8, Word8, Word8)] -> IO ()
setZones s n colours = sendWrapped s (zoneMessage n colours)

closeStrip :: Strip -> IO ()
closeStrip s =
  readIORef (conn s) >>= \case
    Nothing -> pure ()
    Just (sock, reader) -> do
      writeIORef (conn s) Nothing
      killThread reader
      close sock

