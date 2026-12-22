-- | From a picture thumbnail to LED colours.
module Ambilight.Colour
  ( RGB
  , Mode (..)
  , thumbRows
  , boost
  , targetColours
  , rgbToHsv
  , hsvToRgb
  ) where

import Data.Array (Array, listArray, (!))
import qualified Data.ByteString as B

type RGB = (Double, Double, Double)

data Mode = Columns | Single
  deriving (Eq, Show)

-- | Thumbnail height (averaged vertically).
thumbRows :: Int
thumbRows = 8

rgbToHsv :: RGB -> RGB
rgbToHsv (r, g, b)
  | minc == maxc = (0, 0, maxc)
  | otherwise = (frac (h / 6), (maxc - minc) / maxc, maxc)
  where
    maxc = maximum [r, g, b]
    minc = minimum [r, g, b]
    away c = (maxc - c) / (maxc - minc)
    (rc, gc, bc) = (away r, away g, away b)
    h | r == maxc = bc - gc
      | g == maxc = 2 + rc - bc
      | otherwise = 4 + gc - rc
    frac x = x - fromIntegral (floor x :: Int)

hsvToRgb :: RGB -> RGB
hsvToRgb (h, s, v)
  | s == 0 = (v, v, v)
  | otherwise = case i `mod` 6 of
      0 -> (v, t, p)
      1 -> (q, v, p)
      2 -> (p, v, t)
      3 -> (p, q, v)
      4 -> (t, p, v)
      _ -> (v, p, q)
  where
    i = floor (h * 6) :: Int
    f = h * 6 - fromIntegral i
    p = v * (1 - s)
    q = v * (1 - s * f)
    t = v * (1 - s * (1 - f))

-- | Stronger saturation; gamma above 1 darkens dark scenes more.
boost :: Double -> Double -> RGB -> RGB
boost saturation gamma (r, g, b) =
  let (h, s, v) = rgbToHsv (r / 255, g / 255, b / 255)
      (r', g', b') = hsvToRgb (h, min 1 (s * saturation), v ** gamma)
   in (r' * 255, g' * 255, b' * 255)

-- | Picture column -> LED; dark pixels (letterbox bars) are skipped.
targetColours :: Mode -> Double -> Double -> B.ByteString -> [RGB]
targetColours mode saturation gamma frame = map (boost saturation gamma) shaped
  where
    pixels = B.length frame `div` (thumbRows * 3)
    at i = fromIntegral (B.index frame i) :: Double
    column x =
      let lit = [ (r, g, b)
                | y <- [0 .. thumbRows - 1]
                , let i = (y * pixels + x) * 3
                      (r, g, b) = (at i, at (i + 1), at (i + 2))
                , maximum [r, g, b] >= 18 ] -- black bars / background would dull the colour
       in mean lit
    columns = map column [0 .. pixels - 1]
    arr = listArray (0, pixels - 1) columns :: Array Int RGB
    shaped = case mode of
      Single -> replicate pixels (mean [c | c@(r, g, b) <- columns, maximum [r, g, b] > 0])
      -- slight spatial blur: a calmer strip
      Columns -> [mean [arr ! i | i <- [max 0 (x - 2) .. min (pixels - 1) (x + 2)]] | x <- [0 .. pixels - 1]]

mean :: [RGB] -> RGB
mean [] = (0, 0, 0)
mean cs = (avg (\(r, _, _) -> r), avg (\(_, g, _) -> g), avg (\(_, _, b) -> b))
  where
    n = fromIntegral (length cs)
    avg f = sum (map f cs) / n
