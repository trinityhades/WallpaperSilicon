import CoreGraphics
import Foundation
import simd

/// A value that ramps between two points of a particle's life, expressed as life fractions.
struct SceneParticleRamp {
    let start: Double
    let end: Double
    let startTime: Double
    let endTime: Double

    func value(at progress: Double) -> Double {
        start + (end - start) * fraction(at: progress)
    }

    func fraction(at progress: Double) -> Double {
        if progress <= startTime { return 0 }
        if progress >= endTime { return 1 }
        return (progress - startTime) / max(0.000001, endTime - startTime)
    }
}

struct SceneParticleColorRamp {
    let start: SIMD3<Double>
    let end: SIMD3<Double>
    let timing: SceneParticleRamp

    func value(at progress: Double) -> SIMD3<Double> {
        start + (end - start) * timing.fraction(at: progress)
    }
}

/// Multiplier that swings between two values, starting at a random phase per particle.
struct SceneParticleOscillator {
    let frequency: ClosedRange<Double>
    let scale: ClosedRange<Double>

    func value(age: Double, seed: Double) -> Double {
        let speed = frequency.lowerBound + (frequency.upperBound - frequency.lowerBound) * unitRandom(seed + 21.3)
        let wave = (cos(speed * age + unitRandom(seed + 22.9) * 2 * .pi) + 1) * 0.5
        return scale.lowerBound + (scale.upperBound - scale.lowerBound) * wave
    }
}

struct SceneParticleHSVRange {
    let hue: ClosedRange<Double>
    let hueSteps: Int
    let saturation: ClosedRange<Double>
    let value: ClosedRange<Double>

    func color(seed: Double) -> SIMD3<Double> {
        var amount = unitRandom(seed + 6.4)
        if hueSteps > 1 { amount = floor(amount * Double(hueSteps)) / Double(hueSteps - 1) }
        let h = hue.lowerBound + (hue.upperBound - hue.lowerBound) * min(1, amount)
        let s = saturation.lowerBound + (saturation.upperBound - saturation.lowerBound) * unitRandom(seed + 23.6)
        let v = value.lowerBound + (value.upperBound - value.lowerBound) * unitRandom(seed + 24.7)
        func channel(_ offset: Double) -> Double {
            let position = h + offset
            let ramp = min(1, max(0, abs((position - floor(position)) * 6 - 3) - 1))
            return v * (1 + (ramp - 1) * s)
        }
        return SIMD3(channel(0), channel(2.0 / 3), channel(1.0 / 3))
    }
}

/// Initial velocity whose direction drifts smoothly over time, so consecutive
/// particles leave in nearly the same direction.
struct SceneParticleTurbulentVelocity {
    let speed: ClosedRange<Double>
    /// Half-width of the cone around `forwardAngle`, in radians.
    let deviation: Double
    /// Display-space angle of the cone's axis.
    let forwardAngle: Double
    let timeScale: Double
    let phase: ClosedRange<Double>
    /// Sound widens the spread of directions between particles.
    var audio: SceneAudioResponse? = nil

    func velocity(birth: Double, seed: Double, audioLevel: Double = 1) -> CGVector {
        let magnitude = speed.lowerBound + (speed.upperBound - speed.lowerBound) * unitRandom(seed + 25.1)
        let position = birth * timeScale + phase.lowerBound
            + (phase.upperBound - phase.lowerBound) * unitRandom(seed + 26.2) * (audio == nil ? 1 : audioLevel)
        let angle = forwardAngle + deviation * SceneParticleNoise.wave(position)
        return CGVector(dx: cos(angle) * magnitude, dy: sin(angle) * magnitude)
    }
}

/// Velocity that steps around a circle from one particle to the next.
struct SceneParticleSequenceVelocity {
    let minimum: CGVector
    let maximum: CGVector
    let count: Int

    func velocity(index: Int, seed: Double) -> CGVector {
        let amount = unitRandom(seed + 27.4)
        let dx = minimum.dx + (maximum.dx - minimum.dx) * amount
        let dy = minimum.dy + (maximum.dy - minimum.dy) * amount
        let angle = -2 * Double.pi * Double(index % max(1, count)) / Double(max(1, count))
        return CGVector(dx: dx * cos(angle) - dy * sin(angle), dy: dx * sin(angle) + dy * cos(angle))
    }
}

/// Forces that depend on where a particle is, so they have to be integrated.
/// Positions are in the particle system's own space with y pointing down.
indirect enum SceneParticleForce {
    case turbulence(scale: Double, speed: ClosedRange<Double>, timeScale: Double,
        phase: ClosedRange<Double>, mask: SIMD2<Double>)
    case attract(center: SIMD2<Double>, followsPointer: Bool, strength: Double, threshold: Double)
    case vortex(center: SIMD2<Double>, followsPointer: Bool, inner: Double, outer: Double,
        speedInner: Double, speedOuter: Double)
    /// Flocking: keep apart, stay together and match the speed of particles nearby.
    case boids(neighborhood: Double, separation: Double, cohesion: Double, alignment: Double)
    /// A force whose strength follows the sound.
    case audioDriven(SceneParticleForce, SceneAudioResponse)

    func acceleration(position: SIMD2<Double>, time: Double, seed: Double,
        pointer: SIMD2<Double>?, spectrum: SceneAudioSpectrum? = nil, velocity: SIMD2<Double> = .zero,
        neighbors: [SceneParticleForceState] = []) -> SIMD2<Double> {
        switch self {
        case .boids(let neighborhood, let separation, let cohesion, let alignment):
            var center = SIMD2<Double>.zero, heading = SIMD2<Double>.zero, push = SIMD2<Double>.zero
            var count = 0.0
            for other in neighbors {
                let delta = position - other.position
                let distance = simd_length(delta)
                guard distance < neighborhood else { continue }
                center += other.position; heading += other.velocity; count += 1
                if distance > 0.0001 { push += delta / distance * (1 - distance / neighborhood) }
            }
            guard count > 0 else { return .zero }
            return push * separation * neighborhood + (center / count - position) * cohesion
                + (heading / count - velocity) * alignment
        case .audioDriven(let force, let response):
            let level = response.level(in: spectrum)
            guard level > 0 else { return .zero }
            return force.acceleration(position: position, time: time, seed: seed,
                pointer: pointer, spectrum: spectrum) * level
        case .turbulence(let scale, let speed, let timeScale, let phase, let mask):
            let magnitude = speed.lowerBound + (speed.upperBound - speed.lowerBound) * unitRandom(seed + 28.8)
            let offset = phase.lowerBound + (phase.upperBound - phase.lowerBound) * unitRandom(seed + 29.9)
            let shift = offset + time * timeScale
            return SceneParticleNoise.curl(position * scale * 2 + SIMD2(shift, shift * 0.7)) * magnitude * mask
        case .attract(let center, let followsPointer, let strength, let threshold):
            guard let target = Self.target(center, followsPointer, pointer) else { return .zero }
            let delta = target - position
            let distance = simd_length(delta)
            guard distance > 0.0001, distance < threshold else { return .zero }
            return delta / distance * strength
        case .vortex(let center, let followsPointer, let inner, let outer, let speedInner, let speedOuter):
            guard let target = Self.target(center, followsPointer, pointer) else { return .zero }
            let delta = position - target
            let distance = simd_length(delta)
            guard distance > 0.0001 else { return .zero }
            let amount = min(1, max(0, (distance - inner) / max(0.0001, outer - inner)))
            let speed = speedInner + (speedOuter - speedInner) * amount
            // Counter-clockwise on screen for a positive speed.
            return SIMD2(delta.y, -delta.x) / distance * speed
        }
    }

    var needsNeighbors: Bool { if case .boids = self { return true }; return false }

    private static func target(_ center: SIMD2<Double>, _ followsPointer: Bool,
        _ pointer: SIMD2<Double>?) -> SIMD2<Double>? {
        guard followsPointer else { return center }
        return pointer.map { $0 + center }
    }
}

enum SceneParticleNoise {
    /// Smooth, non-repeating curve in -1...1.
    static func wave(_ x: Double) -> Double {
        (sin(x * 2.1 + 0.4) + sin(x * 3.37 + 1.9) * 0.6 + sin(x * 5.23 + 4.1) * 0.4) / 2
    }

    /// Unit direction of a divergence-free field.
    static func curl(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let waves: [(SIMD2<Double>, Double)] = [(SIMD2(1.7, 0.9), 0.3), (SIMD2(-1.1, 2.3), 2.1),
            (SIMD2(2.9, -1.6), 4.4), (SIMD2(0.6, -2.7), 5.2)]
        var gradient = SIMD2<Double>.zero
        for (k, phase) in waves { gradient += k * cos(simd_dot(k, p) * 2 + phase) / simd_length(k) }
        let direction = SIMD2(gradient.y, -gradient.x)
        let length = simd_length(direction)
        return length > 0.0001 ? direction / length : .zero
    }
}

struct SceneParticleForceState {
    var seed: Double
    var age: Double
    var position: SIMD2<Double>
    var velocity: SIMD2<Double>
    /// Scene time of the last update, which tells living particles from left-over ones.
    var time = -Double.infinity
}

/// Remembers integrated particles between frames, so a frame only advances
/// them by the time that passed.
final class SceneParticleForceCache {
    fileprivate var states: [String: [Int: SceneParticleForceState]] = [:]

    func removeAll() { states.removeAll() }

    func advance(system: String, index: Int, from initial: SceneParticleForceState, to age: Double, time: Double,
        step: (SceneParticleForceState, Double) -> SceneParticleForceState) -> SceneParticleForceState {
        var state = initial
        if let cached = states[system]?[index], cached.seed == initial.seed, cached.age <= age { state = cached }
        state = SceneParticleForceCache.integrate(state, to: age, step: step)
        state.time = time
        states[system, default: [:]][index] = state
        return state
    }

    /// Other particles of the system as they were in the current or previous frame.
    func neighbors(system: String, excluding index: Int, at time: Double) -> [SceneParticleForceState] {
        (states[system] ?? [:]).filter { $0.key != index && abs(time - $0.value.time) < 0.15 }.map(\.value)
    }

    static func integrate(_ initial: SceneParticleForceState, to age: Double,
        step: (SceneParticleForceState, Double) -> SceneParticleForceState) -> SceneParticleForceState {
        let duration = age - initial.age
        guard duration > 0 else { return initial }
        // A long catch-up (first frame, seeking) uses coarser steps to stay bounded.
        let count = max(1, min(240, Int((duration * 30).rounded(.up))))
        let interval = duration / Double(count)
        var state = initial
        for _ in 0..<count {
            state = step(state, interval)
            state.age += interval
        }
        state.age = age
        return state
    }
}

/// Replaces or scales a particle's velocity with noise that changes over its life.
enum SceneParticleVelocityRemap {
    case velocity(from: SIMD2<Double>, to: SIMD2<Double>, inputScale: Double)
    /// Slows down and speeds up without turning the particle around.
    case speed(from: Double, to: Double, inputScale: Double)

    func apply(to velocity: SIMD2<Double>, progress: Double, seed: Double) -> SIMD2<Double> {
        func noise(_ salt: Double, _ inputScale: Double) -> Double {
            (SceneParticleNoise.wave(unitRandom(seed + salt) * 100 + progress * inputScale * 0.5) + 1) * 0.5
        }
        switch self {
        case .velocity(let from, let to, let inputScale):
            return from + (to - from) * SIMD2(noise(31.1, inputScale), noise(32.2, inputScale))
        case .speed(let from, let to, let inputScale):
            return velocity * max(0, from + (to - from) * noise(33.3, inputScale))
        }
    }
}

struct SceneParticleRopeTrail {
    /// Seconds of the particle's path that stay visible.
    var duration = 1.0
    var segments = 4
    var fadesOpacity = false
    var fadesSize = false
}

/// The recent path of every particle that draws a ribbon behind itself.
final class SceneParticleTrailHistory {
    private var paths: [String: [Int: [(time: Double, snapshot: SceneParticleSnapshot)]]] = [:]

    func removeAll() { paths.removeAll() }

    /// Evenly spaced points along the path, newest first.
    func links(system: SceneParticleSystem, index: Int, newest: SceneParticleSnapshot,
        time: Double) -> [SceneParticleSnapshot] {
        guard newest.size.width > 0 else { paths[system.id]?[index] = nil; return [] }
        let trail = system.ropeTrail
        var path = paths[system.id]?[index] ?? []
        // A younger particle in the same slot starts a path of its own.
        if let last = path.last, last.snapshot.age > newest.age || last.time > time { path = [] }
        if path.last?.time != time { path.append((time, newest)) }
        while path.count > 2, path[1].time <= time - trail.duration { path.removeFirst() }
        paths[system.id, default: [:]][index] = path
        guard path.count > 1 else { return [] }
        let span = min(trail.duration, time - path[0].time)
        return (0...trail.segments).map { step in
            let fraction = Double(step) / Double(trail.segments)
            let moment = time - span * fraction
            let next = path.firstIndex { $0.time >= moment } ?? path.count - 1
            let a = path[max(0, next - 1)], b = path[next]
            let mix = b.time > a.time ? min(1, max(0, (moment - a.time) / (b.time - a.time))) : 1
            var link = newest
            link.position = CGPoint(x: a.snapshot.position.x + (b.snapshot.position.x - a.snapshot.position.x) * mix,
                y: a.snapshot.position.y + (b.snapshot.position.y - a.snapshot.position.y) * mix)
            if trail.fadesOpacity { link.opacity *= 1 - fraction }
            if trail.fadesSize { link.size.width *= 1 - fraction }
            return link
        }
    }
}

/// Remembers what sound did to each particle system. Loudness cannot be
/// computed from a particle's age afterwards, so births are recorded as they happen.
final class SceneParticleAudioState {
    struct Birth {
        let seed: Double
        let sequence: Int
        let time: Double
        let lifetime: Double
        fileprivate let generation: Int
    }

    private struct SystemState {
        var time: Double?
        /// Fraction of the next particle that has been emitted so far.
        var pending = 0.0
        var emitted = 0
        var nextSlot = 0
        var births: [Int: Birth] = [:]
        /// Levels of each turbulent-velocity initializer, oldest first.
        var velocityLevels: [(time: Double, levels: [Double])] = []
    }

    private(set) var spectrum: SceneAudioSpectrum?
    private var systems: [String: SystemState] = [:]

    func removeAll() { systems.removeAll(); spectrum = nil }

    func birth(system: String, slot: Int) -> Birth? { systems[system]?.births[slot] }

    /// The level when the particle was born.
    func velocityLevel(system: String, initializer: Int, birth: Double) -> Double {
        guard let history = systems[system]?.velocityLevels, !history.isEmpty else { return 0 }
        var low = 0, high = history.count - 1
        while low < high {
            let middle = (low + high) / 2
            if history[middle].time < birth { low = middle + 1 } else { high = middle }
        }
        let levels = history[low].levels
        return levels.indices.contains(initializer) ? levels[initializer] : 0
    }

    /// Moves one system forward to `time`. Repeating the same time has no effect.
    func advance(_ system: SceneParticleSystem, to time: Double, spectrum: SceneAudioSpectrum?) {
        self.spectrum = spectrum
        let velocityResponses = system.turbulentVelocities.map(\.audio)
        let followsVelocity = velocityResponses.contains { $0 != nil }
        guard system.audioEmission != nil || followsVelocity else { return }
        var state = systems[system.id] ?? SystemState()
        if let last = state.time, time < last { state = SystemState() }
        guard state.time != time else { return }
        // After a pause, only the last moment can emit; there is no record of earlier sound.
        let elapsed = min(0.25, time - (state.time ?? time))
        state.time = time

        if followsVelocity {
            state.velocityLevels.append((time, velocityResponses.map { $0?.level(in: spectrum) ?? 1 }))
            let oldest = time - system.lifeRange.upperBound - 1
            if let keep = state.velocityLevels.firstIndex(where: { $0.time >= oldest }), keep > 0 {
                state.velocityLevels.removeFirst(keep)
            }
        }
        if let response = system.audioEmission, let rate = system.emissionRate,
            time <= system.emissionDuration ?? .infinity {
            state.pending += rate * response.level(in: spectrum) * elapsed
            let count = Int(state.pending)
            state.pending -= Double(count)
            for index in 0..<count {
                let birth = time - elapsed * Double(count - 1 - index) / Double(count)
                guard Self.emit(system, at: birth, into: &state) else { break }
            }
        }
        systems[system.id] = state
    }

    /// Fails when every slot still holds a living particle.
    private static func emit(_ system: SceneParticleSystem, at time: Double, into state: inout SystemState) -> Bool {
        let first = system.burstCount, count = system.maxCount - first
        guard count > 0 else { return false }
        for offset in 0..<count {
            let slot = first + (state.nextSlot + offset) % count
            let previous = state.births[slot]
            if let previous, time - previous.time < previous.lifetime { continue }
            let generation = previous.map { $0.generation + 1 } ?? 0
            let seed = system.seed + Double(slot) * 17.719 + Double(generation) * 43.137
            state.births[slot] = Birth(seed: seed, sequence: state.emitted, time: time,
                lifetime: system.particleLifetime(seed: seed), generation: generation)
            state.emitted += 1
            state.nextSlot = (state.nextSlot + offset + 1) % count
            return true
        }
        return false
    }
}

/// Connects a child system to the particles of the system that spawns it.
final class SceneParticleParentLink {
    enum Event { case spawn, follow, death }
    let parent: SceneParticleSystem
    let event: Event
    let probability: Double
    /// Particles reserved for each parent particle.
    let countPerParent: Int

    init(parent: SceneParticleSystem, event: Event, probability: Double, countPerParent: Int) {
        self.parent = parent
        self.event = event
        self.probability = probability
        self.countPerParent = max(1, countPerParent)
    }
}
