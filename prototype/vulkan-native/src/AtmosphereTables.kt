package prism.primary

/**
 * Clear-air response to unit irradiance, indexed by source elevation and relative azimuth. Both
 * celestial bodies share the same tables. Distances in the integrator are km. Cloud extinction is
 * local to the actual ray.
 */
class AtmosphereTables {
    private val transmittance: DoubleArray = DoubleArray(3 * TW * TH)
    private val multiple: DoubleArray = DoubleArray(3 * MW * MH)

    private fun buildTransmittance() {
        for (y in 0 until TH) {
            for (x in 0 until TW) {
                val h = 100 * Math.pow(y.toDouble() / (TH - 1), 2.0)
                val mu = 2.0 * x / (TW - 1) - 1
                val d = boundary(R + h, mu)
                if (d < 0) continue
                var rayleigh = 0.0
                var mie = 0.0
                var ozone = 0.0
                for (j in 0 until 64) {
                    val z = altitude(R + h, mu, (j + 0.5) * d / 64)
                    rayleigh += Math.exp(-z / 8)
                    mie += Math.exp(-z / 1.2)
                    ozone += Math.max(0.0, 1 - Math.abs(z - 25) / 15)
                }
                for (c in 0 until 3) {
                    val tau = RAYLEIGH[c] * rayleigh + 0.00444 * mie + OZONE[c] * ozone
                    transmittance[3 * (y * TW + x) + c] = Math.exp(-tau * d / 64)
                }
            }
        }
    }

    // Integrate radiance and the response to a unit isotropic incident field
    // simultaneously. Their spherical means give the multiple scattering series.
    private fun integrate(
        r: Double,
        mu: Double,
        sunMu: Double,
        cosSun: Double,
        steps: Int,
        multi: Boolean,
        result: DoubleArray,
    ) {
        val limit = boundary(r, mu)
        val rayPhase = 3 * (1 + cosSun * cosSun) / (16 * Math.PI)
        val miePhase = 0.36 / (4 * Math.PI * Math.pow(1.64 - 1.6 * cosSun, 1.5))
        val through = doubleArrayOf(1.0, 1.0, 1.0)
        for (j in 0 until steps) {
            val d0 = Math.abs(limit) * j * j / (steps * steps)
            val d1 = Math.abs(limit) * (j + 1) * (j + 1) / (steps * steps)
            val mid = 0.5 * (d0 + d1)
            val z = altitude(r, mu, mid)
            val sun = (r * sunMu + mid * cosSun) / (R + z)
            val rhoR = Math.exp(-z / 8)
            val rhoM = Math.exp(-z / 1.2)
            val rhoO = Math.max(0.0, 1 - Math.abs(z - 25) / 15)
            for (c in 0 until 3) {
                val ray = RAYLEIGH[c] * rhoR
                val mie = 0.003996 * rhoM
                val extinction = ray + 0.00444 * rhoM + OZONE[c] * rhoO
                val t = Math.exp(-extinction * (d1 - d0))
                val weight = through[c] * (1 - t) / Math.max(1.0e-15, extinction)
                val direct =
                    lookup(transmittance, TW, TH, sun, z, c) * (ray * rayPhase + mie * miePhase)
                val indirect = if (multi) 0.0 else (ray + mie) * lookup(multiple, MW, MH, sun, z, c)
                result[c] += weight * (direct + indirect)
                if (multi) {
                    result[c + 3] += weight * (ray + mie)
                }
                through[c] *= t
            }
        }
        if (multi && limit < 0) {
            val sun = Math.max(0.0, (r * sunMu - limit * cosSun) / R)
            for (c in 0 until 3) {
                result[c] +=
                    through[c] * 0.18 * sun * lookup(transmittance, TW, TH, sun, 0.0, c) / Math.PI
            }
        }
    }

    private fun buildMultiple() {
        val rays = 48
        for (y in 0 until MH) {
            for (x in 0 until MW) {
                val r = R + 100 * Math.pow(y.toDouble() / (MH - 1), 2.0)
                val sun = 2.0 * x / (MW - 1) - 1
                val integral = DoubleArray(6)
                for (k in 0 until rays) {
                    val mu = 2 * (k + 0.5) / rays - 1
                    val cosSun =
                        mu * sun +
                            Math.sqrt((1 - mu * mu) * (1 - sun * sun)) *
                                Math.cos(k * 2.399963229728653)
                    integrate(r, mu, sun, cosSun, 20, true, integral)
                }
                for (c in 0 until 3) {
                    multiple[3 * (y * MW + x) + c] =
                        integral[c] / Math.max(0.001 * rays, rays - integral[c + 3])
                }
            }
        }
    }

    private fun buildSky(
        table: TransportTables,
        physical: Boolean,
        sourceY: Double,
        sky: Int,
        cdf: Int,
        energy: Int,
    ) {
        var sky = sky
        val cumulative = DoubleArray(1 + SKY_TEXELS)
        val rgb = DoubleArray(3)
        for (level in 0 until ALTITUDES.size) {
            for (y in 0 until H) {
                for (x in 0 until W) {
                    // Mirror symmetry about the source meridian saves half the
                    // storage while retaining the original angular resolution.
                    val mu = (y + 0.5) / H
                    val azimuth = Math.PI * (x + 0.5) / W
                    val cosSource =
                        mu * sourceY +
                            Math.sqrt((1 - mu * mu) * (1 - sourceY * sourceY)) * Math.cos(azimuth)
                    if (physical) {
                        java.util.Arrays.fill(rgb, 0.0)
                        integrate(R + ALTITUDES[level], mu, sourceY, cosSource, 32, false, rgb)
                    } else {
                        rgb[0] = 0.43 - 0.27 * Math.sqrt(mu)
                        rgb[1] = 0.62 - 0.22 * Math.sqrt(mu)
                        rgb[2] = 0.91 + 0.14 * Math.sqrt(mu)
                    }
                    for (channel in rgb) {
                        table.putFloat(sky++, channel)
                    }
                    if (level == 0) {
                        val i = y * W + x
                        cumulative[i + 1] =
                            cumulative[i] + 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
                    }
                }
            }
        }
        val total = cumulative[SKY_TEXELS]
        table.putFloat(energy, total / SKY_TEXELS)
        // Equal solid angle. Preserve support for clouds and high-altitude
        // views even when the ground-level reference receives no direct sun.
        for (i in 0..SKY_TEXELS) {
            val uniform = i.toDouble() / SKY_TEXELS
            table.putFloat(
                cdf + i,
                if (total > 0) 0.95 * cumulative[i] / total + 0.05 * uniform else uniform,
            )
        }
    }

    companion object {
        private const val R: Double = 6360.0
        private const val TOP: Double = 6460.0
        private val RAYLEIGH: DoubleArray = doubleArrayOf(0.005802, 0.013558, 0.033100)
        private val OZONE: DoubleArray = doubleArrayOf(0.000650, 0.001881, 0.000085)
        private const val TW: Int = 128
        private const val TH: Int = 48
        private const val MW: Int = 32
        private const val MH: Int = 24
        private const val W: Int = 64
        private const val H: Int = 64
        private val ALTITUDES: DoubleArray = doubleArrayOf(0.0, 0.5, 4.0, 16.0, 50.0, 100.0)
        private val SUN_Y: Double =
            0.7556 / Math.sqrt(0.5667 * 0.5667 + 0.7556 * 0.7556 + 0.3274 * 0.3274)
        private const val BELOW_HORIZON: Int = 6
        private const val ABOVE_HORIZON: Int = 12
        private val SKY_TEXELS: Int = W * H

        @JvmStatic
        fun append(table: TransportTables, physical: Boolean): Int {
            val model = AtmosphereTables()
            if (physical) {
                model.buildTransmittance()
                model.buildMultiple()
            }
            val moving = physical && TransportSettings.CELESTIAL
            val horizon = if (moving) BELOW_HORIZON else 0
            val steps = if (moving) ABOVE_HORIZON else 0
            val slices = horizon + steps + 1
            val header = table.reserve(13)
            table.put(header, store(table, model.transmittance))
            table.put(header + 1, store(table, model.multiple))
            var sky = table.reserve(3 * SKY_TEXELS * ALTITUDES.size * slices)
            var cdf = table.reserve((1 + SKY_TEXELS) * slices)
            val energy = table.reserve(slices)
            table.put(header + 2, sky)
            table.put(header + 3, cdf)
            table.put(header + 4, W)
            table.put(header + 5, H)
            table.put(header + 6, TW)
            table.put(header + 7, TH)
            table.put(header + 8, MW)
            table.put(header + 9, MH)
            table.put(header + 10, horizon)
            table.put(header + 11, steps)
            table.put(header + 12, energy)
            for (i in 0 until slices) {
                // Concentrate samples around sunrise and sunset, where the
                // response changes fastest. The shader inverts this mapping.
                val t = if (moving) (i - horizon).toDouble() / steps else 0.0
                val sourceY = if (moving) t * Math.abs(t) else SUN_Y
                model.buildSky(table, physical, sourceY, sky, cdf, energy + i)
                sky += 3 * SKY_TEXELS * ALTITUDES.size
                cdf += 1 + SKY_TEXELS
            }
            return header
        }

        private fun store(table: TransportTables, values: DoubleArray): Int {
            val start = table.reserve(values.size)
            for (i in 0 until values.size) {
                table.putFloat(start + i, values[i])
            }
            return start
        }

        private fun boundary(r: Double, mu: Double): Double {
            val b = r * mu
            val ground = b * b + R * R - r * r
            if (b < 0 && ground >= 0) return -Math.max(1.0e-10, -b - Math.sqrt(ground))
            return Math.sqrt(Math.max(0.0, b * b + TOP * TOP - r * r)) - b
        }

        private fun altitude(r: Double, mu: Double, d: Double): Double =
            Math.max(0.0, Math.sqrt(r * r + d * (2 * r * mu + d)) - R)

        private fun lookup(
            lut: DoubleArray,
            w: Int,
            h: Int,
            mu: Double,
            z: Double,
            c: Int,
        ): Double {
            var x = Math.clamp(mu * 0.5 + 0.5, 0.0, 1.0) * (w - 1)
            var y = Math.sqrt(Math.clamp(z * 0.01, 0.0, 1.0)) * (h - 1)
            val i = Math.min(w - 2, x.toInt())
            val j = Math.min(h - 2, y.toInt())
            val a = 3 * (j * w + i) + c
            val b = a + 3 * w
            x -= i.toDouble()
            y -= j.toDouble()
            return (1 - y) * ((1 - x) * lut[a] + x * lut[a + 3]) +
                y * ((1 - x) * lut[b] + x * lut[b + 3])
        }
    }
}
