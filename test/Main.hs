{-# LANGUAGE OverloadedStrings #-}

-- | No TV or LED strip needed. The decoding test needs ffmpeg.
module Main (main) where

import Ambilight.A3
import Ambilight.Capture
import Ambilight.Colour
import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.MVar
import Control.Exception (bracket, finally)
import Control.Monad (forM_)
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import qualified Data.ByteString as B
import Data.IORef
import Data.List (nub)
import Numeric (readHex)
import System.Directory (findExecutable)
import Test.Tasty
import Test.Tasty.HUnit

type Px = (Int, Int, Int)

red, blue, black :: Px
red = (200, 0, 0)
blue = (0, 0, 200)
black = (0, 0, 0)

frame :: [[Px]] -> B.ByteString
frame rows = B.pack [fromIntegral c | row <- rows, (r, g, b) <- row, c <- [r, g, b]]

colours :: Mode -> B.ByteString -> [Px]
colours mode = map (\(r, g, b) -> (round r, round g, round b)) . targetColours mode 1 1

colourTests :: TestTree
colourTests =
  testGroup "colours"
    [ testCase "columns follow the picture" $ do
        let out = colours Columns (frame (replicate thumbRows (replicate 10 red <> replicate 10 blue)))
        (length out, head out, last out) @?= (20, red, blue)
    , testCase "letterbox does not darken" $ do
        let rows = replicate 2 (replicate 10 black) <> replicate (thumbRows - 4) (replicate 10 red) <> replicate 2 (replicate 10 black)
        colours Columns (frame rows) @?= replicate 10 red
    , testCase "single is the mean" $
        colours Single (frame (replicate thumbRows (replicate 5 red <> replicate 5 blue))) @?= replicate 10 (100, 0, 100)
    , testCase "black picture" $
        forM_ [Columns, Single] $ \m -> colours m (B.replicate (10 * thumbRows * 3) 0) @?= replicate 10 black
    , testCase "boost stays in range" $
        forM_ [(255, 255, 255), (255, 10, 0), (1, 2, 3)] $ \c -> do
          let (r, g, b) = boost 5 1.2 c
          assertBool (show c) (all (\v -> v >= 0 && v <= 255) [r, g, b])
    , testCase "same as Python colorsys" $ do
        let same (a, b, c) (x, y, z) = all ((< 1e-9) . abs) [a - x, b - y, c - z]
        assertBool "hsv" (same (rgbToHsv (0.2, 0.4, 0.6)) (0.5833333333333334, 0.6666666666666666, 0.6))
        assertBool "rgb" (same (hsvToRgb (0.95, 0.5, 0.8)) (0.8, 0.4, 0.5200000000000004))
        assertBool "boost" (same (boost 1.3 1.2 (200, 120, 40)) (190.51446640663366, 95.25723320331683, 0))
    , testCase "same as the Python version" $ do
        let input = B.pack [fromIntegral ((i * i * 37 + 11 * i) `mod` 256) | i <- [0 .. 12 * thumbRows * 3 - 1 :: Int]]
            near xs ys = length xs == length ys && and (zipWith (\(a, b, c) (x, y, z) -> all ((< 1e-5) . abs) [a - x, b - y, c - z]) xs ys)
            python =
              [ (84.253964, 89.494641, 105.965341), (101.816526, 102.940138, 106.310974), (89.315176, 102.139919, 119.086901)
              , (95.105549, 105.767926, 128.019843), (108.87402, 109.812278, 137.49089), (109.791313, 108.390639, 133.602776)
              , (102.829539, 99.078479, 137.057962), (127.592041, 99.329335, 119.715549), (122.296662, 106.605769, 124.604146)
              , (124.604146, 106.605769, 114.912712), (127.37823, 110.008471, 113.482423), (129.161813, 113.686204, 109.817302) ]
        assertBool "columns" (near (targetColours Columns 1.3 1.2 input) python)
        assertBool "single" (near (targetColours Single 1.3 1.2 input) (replicate 12 (109.580675, 104.610429, 120.285819)))
    ]

hex :: String -> B.ByteString
hex [] = B.empty
hex (a : b : rest) = B.cons (fst (head (readHex [a, b]))) (hex rest)
hex _ = error "odd hex"

-- | Expected bytes come from flux_led 1.2.0 (ProtocolLEDENETAddressableA3).
protocolTests :: TestTree
protocolTests =
  testGroup "A3 protocol"
    [ testCase "messages as flux_led sends them" $ do
        wrapped 0 (checksummed [0x81, 0x8A, 0x8B]) @?= hex "b0b1b2b3000101000004818a8b96f8"
        wrapped 1 stripSettingQuery @?= hex "b0b1b2b30001010100056312210fa518"
        wrapped 2 (powerMessage True) @?= hex "b0b1b2b300010102000471230fa314"
        wrapped 3 (powerMessage False) @?= hex "b0b1b2b300010103000471240fa417"
        wrapped 4 (zoneMessage 5 [(1, 2, 3), (4, 5, 6)])
          @?= hex "b0b1b2b3000101040018590018010203010203040506040506040506001e0164002d3e"
        wrapped 5 (zoneMessage 3 [(255, 0, 10), (0, 255, 0), (9, 8, 7)])
          @?= hex "b0b1b2b3000101050012590012ff000a00ff00090807001e0164000efb"
    , testCase "answers, wrapped or not" $ do
        let config = hex "b0b1b2b30001013700" <> "\x0b" <> hex "00630032000104033201d0aa"
            state = hex "8135232561050010000000000a00" -- 14 bytes
            (msgs, rest) = parseMessages (config <> state <> hex "b0b1")
        map B.length msgs @?= [11, 14]
        rest @?= hex "b0b1"
    , testCase "talks to a controller" $ fakeController
    ]

-- | A fake controller on port 5577 of the loopback interface: answers the
-- state and the strip settings, records everything.
fakeController :: IO ()
fakeController = do
  received <- newIORef B.empty
  listening <- newEmptyMVar
  bracket (forkIO (serve received listening)) killThread $ \_ -> do
    takeMVar listening
    strip <- connectStrip "127.0.0.1"
    ( do
        st <- status strip
        (isOn st, points st) @?= (Just False, Just 50)
        setPower strip True
        setZones strip 50 [(1, 2, 3)]
        threadDelay 300000
        readIORef received
          >>= (@?= stateQuery <> wrapped 0 stripSettingQuery <> wrapped 1 (powerMessage True)
                 <> wrapped 2 (zoneMessage 50 [(1, 2, 3)]))
      ) `finally` closeStrip strip
  where
    serve received listening = do
      let hints = defaultHints {addrFlags = [AI_NUMERICHOST, AI_NUMERICSERV], addrSocketType = Stream}
      addr : _ <- getAddrInfo (Just hints) (Just "127.0.0.1") (Just "5577")
      bracket (openSocket addr) close $ \server -> do
        setSocketOption server ReuseAddr 1
        bind server (addrAddress addr)
        listen server 1
        putMVar listening ()
        (client, _) <- accept server
        let loop = do
              d <- recv client 4096
              if B.null d then pure () else do
                modifyIORef' received (<> d)
                answer client d
                loop
        loop `finally` close client
    answer client d
      | B.isPrefixOf (hex "818a8b") d = sendAll client (hex "8135242561050010000000000a00")
      | B.isInfixOf (hex "6312210f") d = sendAll client (wrapped 0x37 (hex "00630032000104033201d0"))
      | otherwise = pure ()

decodingTests :: TestTree
decodingTests =
  testCase "decodes the generated picture" $
    findExecutable "ffmpeg" >>= \case
      Nothing -> putStrLn "skipped: no ffmpeg"
      Just _ -> do
        reader <- newReader 30
        done <- newEmptyMVar
        _ <- forkIO (runReader TestPicture reader `finally` putMVar done ())
        let wait n = readIORef (latest reader) >>= \case
              Just d -> pure (Just d)
              Nothing | n > (0 :: Int) -> threadDelay 100000 >> wait (n - 1)
              _ -> pure Nothing
        d <- wait 100
        stopReader reader
        takeMVar done
        case d of
          Nothing -> assertFailure "no picture"
          Just bytes -> do
            B.length bytes @?= 30 * thumbRows * 3
            assertBool "varied" (length (nub (B.unpack bytes)) > 10)

main :: IO ()
main = defaultMain (testGroup "tv-ambilight" [colourTests, protocolTests, decodingTests])

